#if os(iOS)
@preconcurrency import CarPlay
import Foundation
import MediaPlayer
import Observation
import os
import PrimuseKit
import XCTest
@testable import Primuse

/// 同一章在锁屏、CarPlay、手表、小组件、播放页和目录里是同一个名字。
@MainActor
final class SpokenWordNamesTests: XCTestCase {
    private struct Fixture {
        let library: MusicLibrary
        let player: AudioPlayerService
        let remote: TestMediaRemoteClient
        let songs: [Song]

        /// 锁屏上的书名与下面一行。
        @MainActor var lockScreen: [String?] {
            [MPMediaItemPropertyTitle, MPMediaItemPropertyArtist].map { remote.nowPlayingInfo?[$0] as? String }
        }
    }

    /// 一本书放进曲库(目录也写好了),播放器停着不出声。
    private func makeFixture(_ songs: [Song]) async throws -> Fixture {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("spoken-names-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let library = closingAtTeardown(MusicLibrary(storageDirectory: directory))
        library.addSongs(songs)
        await library.waitForPendingIndex()
        await library.waitForCatalogMirror()

        let suite = "spoken-names-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let remote = TestMediaRemoteClient()
        let player = AudioPlayerService(
            library: library,
            playbackSettings: PlaybackSettingsStore(
                defaults: defaults, cloudSync: CloudKVSSync(store: nil, defaults: defaults, observing: nil)
            ),
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            mediaRemote: remote,
            activateAudioSession: { _ in XCTFail("Names must not start audio") }
        )
        let modes = ListeningPlayModeStore.shared.ledger
        // 登记得晚的先做:先放下播放器,再关曲库,最后删目录。
        addTeardownBlock { @MainActor in
            player.currentSong = nil
            player.stop()
            player.mediaRemote.removeAllTargets()
            player.persistPlaybackSession(flushImmediately: true)
            XCTAssertNil(player.playbackSessionPersistence.drain().failureDescription)
            ListeningPlayModeStore.shared.update { $0 = modes }
            for song in songs { SpokenWordStore.shared.clearPosition(forSongID: song.id) }
        }
        return Fixture(library: library, player: player, remote: remote, songs: songs)
    }

    private func chapter(
        _ title: String, track: Int, file: String, album: String = "【演播甲】纸灯记", genre: String = "Audiobook",
        path: String? = nil, source: String = "books"
    ) -> Song {
        Song(
            id: UUID().uuidString, title: title, albumTitle: album, artistName: "演播甲", albumArtistName: "刘示文",
            trackNumber: track, duration: 600, fileFormat: .mp3,
            filePath: path ?? "/Books/纸灯记/\(file).mp3", sourceID: source, genre: genre
        )
    }

    private func start(_ song: Song, in fixture: Fixture) {
        fixture.player.setQueue(fixture.songs, startAt: fixture.songs.firstIndex { $0.id == song.id } ?? 0)
        fixture.player.currentSong = song
        fixture.player.updateNowPlayingInfo()
    }

    func testEverySurfaceWritesTheSameChapter() async throws {
        let f = try await makeFixture([
            chapter("01-风起（限免礼包）", track: 1, file: "a"),
            // 标签只是把书名又写一遍:用文件名。
            chapter("纸灯记", track: 2, file: "02-河岸来信"),
            chapter("《纸灯记》第3章 归途", track: 3, file: "c"),
        ])
        for (song, name) in zip(f.songs, ["1. 风起", "2. 河岸来信", "第3章 归途"]) {
            start(song, in: f)
            XCTAssertEqual(f.lockScreen, ["纸灯记", name])
            XCTAssertEqual(f.remote.nowPlayingInfo?[MPMediaItemPropertyAlbumTitle] as? String, "纸灯记")
            // 播放页、迷你条。
            XCTAssertEqual(SpokenWordPlayerText.bookTitle(f.player), "纸灯记")
            XCTAssertEqual(SpokenWordPlayerText.partTitle(f.player), name)
            XCTAssertEqual(SpokenWordPlayerText.author(f.player), "刘示文")
            XCTAssertEqual(SpokenWordPlayerText.narrator(f.player), "演播甲")
            // 目录与车上的目录。
            let row = try XCTUnwrap(f.player.spokenWordContentsRows(live: true).first(where: \.isCurrent))
            XCTAssertEqual(row.line, name)
            let item = CarPlaySceneDelegate.chapterItem(row)
            XCTAssertEqual(item.text, name)
            XCTAssertTrue(item.isPlaying)
            // 手表与小组件。
            let watch = WatchSessionBridge.text(for: song, player: f.player, library: f.library)
            XCTAssertEqual([watch.title, watch.artist, watch.album], ["纸灯记", name, "纸灯记"])
            XCTAssertEqual(f.player.nowPlayingItemText.title, name)
            let widget = try XCTUnwrap(f.player.widgetSpokenWordInfo())
            XCTAssertEqual(widget.bookTitle, "纸灯记")
            XCTAssertEqual(widget.bookAuthor, "刘示文")
            XCTAssertEqual(f.player.spokenWordQueueTitle(for: song), name)
        }
        // 队列、车上的队列和手表的队列里别的章节也是这几个名字;旁边写着同一个序号时不重复。
        XCTAssertEqual(f.songs.map { f.player.spokenWordQueueTitle(for: $0) }, ["1. 风起", "2. 河岸来信", "第3章 归途"])
        XCTAssertEqual(f.player.spokenWordQueueTitle(for: f.songs[0], besideNumber: 1), "风起")
        // 车上「即将播放」:自带序号的章节写自己的序号,没有的照旧写第几首。
        XCTAssertEqual(f.player.queueTitle(for: f.songs[1], ordinal: 1), "2. 河岸来信")
        XCTAssertEqual(f.player.queueTitle(for: f.songs[2], ordinal: 2), "2. 第3章 归途")
        let digest = f.player.makeWatchQueueDigestSnapshot(byteBudget: 55_000, perItemOverhead: 24)
        XCTAssertEqual(digest.titles, ["1. 风起", "2. 河岸来信", "第3章 归途"])
        XCTAssertEqual(f.player.sleepChapterChoices.map(\.title), ["第3章 归途"])
        // 歌曲自己的标题不动。
        XCTAssertEqual(f.player.queueEntries.map(\.song.title), f.songs.map(\.title))
        XCTAssertEqual(f.library.song(id: f.songs[0].id)?.title, "01-风起（限免礼包）")
    }

    func testBookPageAndShelfUseTheSameNames() async throws {
        let f = try await makeFixture([
            chapter("01-风起", track: 1, file: "a"), chapter("纸灯记 02", track: 2, file: "02"),
        ])
        start(f.songs[1], in: f)
        let book = try XCTUnwrap(f.player.currentSpokenWordBook)
        XCTAssertEqual(book.title, "【演播甲】纸灯记")
        XCTAssertEqual(SpokenWordBookSupport.title(of: book), "纸灯记")
        XCTAssertEqual(SpokenWordBookSupport.names(of: book).credit, "刘示文 · 演播甲")
        let page = SpokenWordBookSupport.chapterNames(in: book, metadata: nil, player: f.player, library: f.library)
        XCTAssertEqual(page.map(\.title), ["风起", SpokenWordNaming.numbered(2)])
        XCTAssertEqual(page.map(\.title), f.player.spokenWordContentsRows().map(\.title))
        XCTAssertEqual(f.lockScreen, ["纸灯记", SpokenWordNaming.numbered(2)])
        XCTAssertEqual(
            SpokenWordBookSupport.chapterTitle(of: book.items[0], in: book, library: f.library), "1. 风起"
        )
        // 拖动排序的那一页写同样的名字,换的只是拿去显示的那一份。
        let reorder = SpokenWordChapterReorderTarget(book: book, songs: f.songs, library: f.library)
        XCTAssertEqual(reorder.songs.map(\.title), ["1. 风起", SpokenWordNaming.numbered(2)])
        XCTAssertEqual(reorder.songs.map(\.id), f.songs.map(\.id))
        XCTAssertEqual(f.library.song(id: f.songs[1].id)?.title, "纸灯记 02")
        let car = CarPlayListeningShortcuts.entry(
            .spokenWord, library: f.library, player: f.player, lists: CarPlayCatalogLists()
        )
        XCTAssertEqual(car?.detail, "纸灯记 · \(SpokenWordNaming.numbered(2))")
    }

    func testLockScreenFollowsTheMarksInsideALongFile() async throws {
        let f = try await makeFixture([chapter("纸灯记", track: 1, file: "纸灯记")])
        start(f.songs[0], in: f)
        // 还没有章节:下面一行让给作者,小组件的大字就是书名,不写两遍。
        XCTAssertEqual(f.lockScreen, ["纸灯记", "刘示文"])
        XCTAssertNil(SpokenWordPlayerText.partTitle(f.player))
        XCTAssertNil(f.player.widgetSpokenWordInfo()?.bookTitle)
        XCTAssertEqual(f.player.nowPlayingItemText.subtitle, "刘示文")

        f.player.spokenWordChapters = [
            MediaChapter(startTime: 0, title: "第一章 来信"), MediaChapter(startTime: 200, title: " "),
            MediaChapter(startTime: 400, title: "第三章 灯塔"),
        ]
        f.player.currentTime = 1
        f.player.refreshCurrentChapter()
        XCTAssertEqual(f.lockScreen, ["纸灯记", "第一章 来信"])
        XCTAssertEqual(f.player.nowPlayingItemText.title, "第一章 来信")
        XCTAssertEqual(f.player.widgetSpokenWordInfo()?.bookTitle, "纸灯记")
        // 同一章里播放位置往前走,一次也不重发。
        let published = f.remote.nowPlayingInfoPublishCount
        for second in 2...199 {
            f.player.currentTime = TimeInterval(second)
            f.player.refreshCurrentChapter()
        }
        XCTAssertEqual(f.remote.nowPlayingInfoPublishCount, published)
        // 走进下一章只发一次。没写名字的章节按第几章来叫,和目录一样。
        f.player.currentTime = 200
        f.player.refreshCurrentChapter()
        XCTAssertEqual(f.remote.nowPlayingInfoPublishCount, published + 1)
        XCTAssertEqual(f.lockScreen, ["纸灯记", SpokenWordNaming.numbered(2)])
        f.player.currentTime = 401
        f.player.refreshCurrentChapter()
        XCTAssertEqual(f.lockScreen, ["纸灯记", "第三章 灯塔"])
        XCTAssertEqual(
            f.player.spokenWordContentsRows().map(\.line), ["第一章 来信", SpokenWordNaming.numbered(2), "第三章 灯塔"]
        )
        XCTAssertEqual(
            WatchSessionBridge.text(for: f.songs[0], player: f.player, library: f.library).artist, "第三章 灯塔"
        )
    }

    func testVolumeWithMarksWritesFileAndMark() async throws {
        let f = try await makeFixture([chapter("第一卷", track: 1, file: "1"), chapter("第二卷", track: 2, file: "2")])
        start(f.songs[1], in: f)
        f.player.spokenWordChapters = [
            MediaChapter(startTime: 0, title: "楔子"), MediaChapter(startTime: 60, title: "第一章 灯塔"),
        ]
        f.player.currentTime = 61
        f.player.refreshCurrentChapter()
        XCTAssertEqual(f.lockScreen, ["纸灯记", "第二卷 · 第一章 灯塔"])
        XCTAssertEqual(SpokenWordPlayerText.partTitle(f.player), "第二卷 · 第一章 灯塔")
        XCTAssertEqual(f.player.spokenWordQueueTitle(for: f.songs[1]), "第二卷")
        // 目录只有两卷，卷里的章节不展开；循环锁在卷里的哪一章，都标在这一卷那一行上，也从那里取消。
        let rows = f.player.spokenWordContentsRows(live: true)
        XCTAssertEqual(rows.map(\.title), ["第一卷", "第二卷"])
        f.player.setSpokenWordChapterRepeat(true)
        XCTAssertEqual(f.player.spokenWordChapterRepeat?.chapterIndex, 1)
        XCTAssertEqual(rows.map { f.player.isRepeatingSpokenWordRow($0) }, [false, true])
        f.player.repeatSpokenWordContentsRow(rows[1])
        XCTAssertFalse(f.player.isRepeatingCurrentSpokenWordChapter)
    }

    func testServerNamesThatArriveLateReachTheLockScreenOnce() async throws {
        let paths = (1...3).map { TingReaderAPIProtocol.trackPath(bookID: "b", chapterID: "90\($0)", fileExtension: "mp3") }
        let f = try await makeFixture([
            chapter("001-纸船", track: 1, file: "", path: paths[0], source: "ting"),
            chapter("纸灯记", track: 2, file: "", path: paths[1], source: "ting"),
            chapter("纸灯记", track: 3, file: "", path: paths[2], source: "ting"),
        ])
        start(f.songs[1], in: f)
        // 服务器的路径只是编号,读不出名字。
        XCTAssertEqual(f.lockScreen, ["纸灯记", SpokenWordNaming.numbered(2)])
        XCTAssertEqual(f.player.spokenWordQueueTitle(for: f.songs[0]), "1. 纸船")
        let published = f.remote.nowPlayingInfoPublishCount
        f.player.adoptServerSpokenWordChapters(.init(
            fileTitles: [f.songs[0].id: "纸船", f.songs[1].id: "归途", f.songs[2].id: "尾声"]
        ))
        XCTAssertEqual(f.lockScreen, ["纸灯记", "归途"])
        XCTAssertEqual(f.player.spokenWordContentsRows().map(\.title), ["纸船", "归途", "尾声"])
        XCTAssertEqual(f.songs.map { f.player.spokenWordQueueTitle(for: $0) }, ["纸船", "归途", "尾声"])
        XCTAssertEqual(f.remote.nowPlayingInfoPublishCount, published + 1)
        f.player.republishSpokenWordNamesIfChanged()
        XCTAssertEqual(f.remote.nowPlayingInfoPublishCount, published + 1)
    }

    /// 书名和章节名只看整本书:走到别人读的那一章,锁屏、目录、书架和书页仍是同一个书名、同一套章节名。
    func testTheBookKeepsItsNameWhoeverReadsTheChapter() async throws {
        var songs = [
            chapter("《纸灯记》第1章 风起", track: 1, file: "a"), chapter("《纸灯记》第2章 灯塔", track: 2, file: "b"),
            chapter("《纸灯记》第3章 归途", track: 3, file: "c"), chapter("纸灯记", track: 4, file: "04-归舟"),
            chapter("《纸灯记》第5章 尾声", track: 5, file: "e"),
        ]
        songs[2].artistName = "演播乙"
        songs[3].artistName = "演播乙"
        let f = try await makeFixture(songs)
        for (song, name) in zip(f.songs, ["第1章 风起", "第2章 灯塔", "第3章 归途", "4. 归舟", "第5章 尾声"]) {
            start(song, in: f)
            let book = try XCTUnwrap(f.player.currentSpokenWordBook)
            XCTAssertEqual(SpokenWordBookSupport.title(of: book), "纸灯记")
            XCTAssertEqual(f.lockScreen, [SpokenWordBookSupport.title(of: book), name])
            XCTAssertEqual(f.player.spokenWordContentsRows().first(where: \.isCurrent)?.line, name)
            XCTAssertEqual(SpokenWordPlayerText.narrator(f.player), song.artistName)
            // 书架上的书名以前跟着封面那一章的演播走。
            let shelf = SpokenWordBookPresentationResolver.shelfHeader(for: book, coverSong: song)
            XCTAssertEqual([shelf.displayTitle, shelf.creditLine], ["纸灯记", "刘示文 · 演播甲"])
        }
    }

    func testAOneFileBookIsWrittenTheSameInTheQueue() async throws {
        let f = try await makeFixture([chapter("【演播甲】纸灯记", track: 1, file: "whole")])
        start(f.songs[0], in: f)
        XCTAssertEqual(f.lockScreen, ["纸灯记", "刘示文"])
        XCTAssertEqual(f.player.spokenWordQueueTitle(for: f.songs[0], besideNumber: 1), "纸灯记")
        XCTAssertEqual(f.player.queueTitle(for: f.songs[0], ordinal: 1), "1. 纸灯记")
        XCTAssertEqual(f.player.makeWatchQueueDigestSnapshot(byteBudget: 55_000, perItemOverhead: 24).titles, ["纸灯记"])
        XCTAssertEqual(f.player.sleepChapterChoices.map(\.title), ["纸灯记"])
    }

    /// 短篇集里和书同名的那一篇:目录和队列照写它的名字,锁屏上面已经是它,下面写作者。
    func testTheStoryNamedAfterTheBookKeepsItsName() async throws {
        let titles = ["河岸来信", "纸灯记", "灯塔"]
        let f = try await makeFixture(titles.enumerated().map { offset, title in
            chapter(title, track: offset + 1, file: "",
                    path: TingReaderAPIProtocol.trackPath(bookID: "s", chapterID: "80\(offset)", fileExtension: "mp3"), source: "ting")
        })
        start(f.songs[1], in: f)
        XCTAssertEqual(f.player.spokenWordContentsRows().map(\.line), titles)
        XCTAssertEqual(f.songs.map { f.player.spokenWordQueueTitle(for: $0) }, titles)
        XCTAssertEqual(f.lockScreen, ["纸灯记", "刘示文"])
    }

    func testServerChapterNamesWinOverTheFilesOwnWhicheverComesFirst() async throws {
        let path = AudiobookshelfAPIProtocol.trackPath(itemID: "b", kind: .file(ino: "1201"), fileExtension: "m4b")
        let file = [MediaChapter(startTime: 0, title: "Track 1"), MediaChapter(startTime: 300, title: "Track 2")]
        let server = [MediaChapter(startTime: 0, title: "第一章 来信"), MediaChapter(startTime: 300, title: "第二章 灯塔")]
        for serverFirst in [true, false] {
            let f = try await makeFixture([chapter("纸灯记", track: 1, file: "", path: path, source: "abs")])
            start(f.songs[0], in: f)
            f.player.currentTime = 310
            if serverFirst {
                f.player.adoptServerSpokenWordChapters(.init(chapters: server))
                f.player.adoptFileSpokenWordMarks(file)
            } else {
                f.player.adoptFileSpokenWordMarks(file)
                XCTAssertEqual(f.lockScreen, ["纸灯记", "Track 2"])
                f.player.adoptServerSpokenWordChapters(.init(chapters: server))
            }
            XCTAssertEqual(f.lockScreen, ["纸灯记", "第二章 灯塔"], "server first: \(serverFirst)")
            XCTAssertEqual(f.player.spokenWordContentsRows().map(\.line), ["第一章 来信", "第二章 灯塔"])
        }

        // 服务器把整个文件只当一章,文件里分得更细:用文件的。下标还是 0,锁屏也要换,只发一次。
        let f = try await makeFixture([chapter("纸灯记", track: 1, file: "", path: path, source: "abs")])
        start(f.songs[0], in: f)
        f.player.currentTime = 10
        f.player.adoptServerSpokenWordChapters(.init(chapters: [MediaChapter(startTime: 0, title: "上册")]))
        XCTAssertEqual(f.lockScreen, ["纸灯记", "上册"])
        let published = f.remote.nowPlayingInfoPublishCount
        f.player.adoptFileSpokenWordMarks(file)
        XCTAssertEqual(f.player.currentChapterIndex, 0)
        XCTAssertEqual(f.lockScreen, ["纸灯记", "Track 1"])
        XCTAssertEqual(f.player.spokenWordContentsRows().map(\.line), ["Track 1", "Track 2"])
        XCTAssertEqual(f.remote.nowPlayingInfoPublishCount, published + 1)

        // 「本章结束后停止」锁在 300 秒开始的那一章:换成分得更细的清单后仍是那一章,不会当成已经听完。
        f.player.currentTime = 310
        f.player.refreshCurrentChapter()
        f.player.sleepStopAfterChapter = SpokenWordChapterSleepLock(songID: f.songs[0].id, chapterIndex: 1)
        f.player.adoptServerSpokenWordChapters(.init(
            chapters: [0.0, 100, 200, 300, 400].map { MediaChapter(startTime: $0, title: "第\(Int($0))秒") }
        ))
        XCTAssertEqual(f.player.currentChapterIndex, 3)
        XCTAssertEqual(f.player.sleepStopAfterChapter?.chapterIndex, 3)
        // 在睡眠定时里选好一章之后它才改了名:仍是那一章,点「开始」照样生效。
        let picked = try XCTUnwrap(f.player.sleepChapterChoices.last)
        f.player.adoptServerSpokenWordChapters(.init(
            chapters: [0.0, 100, 200, 300, 400].map { MediaChapter(startTime: $0, title: "第\(Int($0))秒之后") }
        ))
        XCTAssertTrue(f.player.scheduleSleep(after: picked))
        XCTAssertEqual(f.player.selectedChapterSleep?.chapter.title, "第400秒之后")
        f.player.cancelSleep()
    }

    /// 车机的列表和菜单栏盯着这个值:名字晚到、在服务器上改过、自己改过都要叫醒它们。
    func testWhoeverListsTheChaptersIsToldWhenTheirNamesChange() async throws {
        let f = try await makeFixture([chapter("01-风起", track: 1, file: "a"), chapter("02-灯塔", track: 2, file: "b")])
        start(f.songs[1], in: f)
        let woken = OSAllocatedUnfairLock(initialState: 0)
        func watch() -> Int {
            withObservationTracking { f.player.spokenWordNamesRevision } onChange: { woken.withLock { $0 += 1 } }
        }
        // 正在放的这一章没变,队列里前一章的名字到了。
        var revision = watch()
        f.player.adoptServerSpokenWordChapters(.init(fileTitles: [f.songs[0].id: "纸船"]))
        XCTAssertEqual(woken.withLock { $0 }, 1)
        XCTAssertNotEqual(f.player.spokenWordNamesRevision, revision)
        XCTAssertEqual(f.player.spokenWordQueueTitle(for: f.songs[0]), "纸船")
        // 在服务器上只改了名字,条数一样。
        revision = watch()
        f.player.adoptServerSpokenWordChapters(.init(fileTitles: [f.songs[0].id: "纸鹤"]))
        XCTAssertEqual(woken.withLock { $0 }, 2)
        XCTAssertNotEqual(f.player.spokenWordNamesRevision, revision)
        XCTAssertEqual(f.player.spokenWordQueueTitle(for: f.songs[0]), "纸鹤")
        // 在手机上改名。
        revision = watch()
        f.library.saveGeneratedChapterRecord(.init(
            id: f.songs[1].id, chapters: [.init(startTime: 0, title: "二、海边的灯塔")],
            transcriptFingerprint: "text", providerName: "Local"
        ))
        let deadline = Date().addingTimeInterval(3)
        while woken.withLock({ $0 }) < 3, Date().timeIntervalSinceReferenceDate < deadline.timeIntervalSinceReferenceDate {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(woken.withLock { $0 }, 3)
        XCTAssertNotEqual(f.player.spokenWordNamesRevision, revision)
    }

    func testListeningHistoryWritesTheSameNames() async throws {
        let whole = AudiobookshelfAPIProtocol.trackPath(itemID: "one", kind: .file(ino: "9"), fileExtension: "m4b")
        let f = try await makeFixture([
            chapter("《纸灯记》第1章 风起", track: 1, file: "a"), chapter("纸灯记", track: 2, file: "02-河岸来信"),
            // 服务器给只有一个文件的书也记曲目号 1。
            chapter("雾港", track: 1, file: "", album: "雾港", path: whole, source: "abs"),
        ])
        func entry(_ song: Song, kind: ListeningSpace = .spokenWord) -> PlayHistoryStore.Entry {
            PlayHistoryStore.Entry(
                songID: song.id, songTitle: song.title, artistName: song.artistName ?? "", albumTitle: song.albumTitle ?? "",
                playedAt: Date(), listenedSec: 60, sourceID: song.sourceID,
                content: PlayHistoryStore.Content(kind: kind, filePath: song.filePath)
            )
        }
        for (song, headline) in zip(f.songs, ["第1章 风起", "2. 河岸来信", "雾港"]) {
            start(song, in: f)
            let names = try XCTUnwrap(SpokenWordBookSupport.recordedNames(entry(song), song: song, library: f.library))
            XCTAssertEqual(names.itemTitle, headline)
            XCTAssertEqual(names.itemTitle, f.player.nowPlayingItemText.title)
            XCTAssertEqual(names.title, f.lockScreen[0])
            XCTAssertEqual(names.part, f.player.spokenWordNames?.part)
        }
        // 这一章已经不在曲库里:照记录里的路径认,不写成书名。
        XCTAssertEqual(
            SpokenWordBookSupport.recordedNames(entry(f.songs[1]), song: nil, library: f.library)?.itemTitle, "02-河岸来信"
        )
        XCTAssertNil(SpokenWordBookSupport.recordedNames(entry(f.songs[1], kind: .music), song: f.songs[1], library: f.library))
    }

    func testRenamingAChapterWhileItPlaysChangesTheLockScreen() async throws {
        let f = try await makeFixture([chapter("01-风起", track: 1, file: "a"), chapter("02-灯塔", track: 2, file: "b")])
        start(f.songs[1], in: f)
        XCTAssertEqual(f.lockScreen, ["纸灯记", "2. 灯塔"])
        f.library.saveGeneratedChapterRecord(.init(
            id: f.songs[1].id, chapters: [.init(startTime: 0, title: "二、海边的灯塔")],
            transcriptFingerprint: "text", providerName: "Local"
        ))
        let deadline = Date().addingTimeInterval(3)
        while f.lockScreen[1] != "二、海边的灯塔", Date().timeIntervalSinceReferenceDate < deadline.timeIntervalSinceReferenceDate {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(f.lockScreen, ["纸灯记", "二、海边的灯塔"])
        XCTAssertEqual(f.player.spokenWordContentsRows().map(\.title), ["风起", "二、海边的灯塔"])
    }

    func testReorderingChaptersKeepsTheLockScreenAndContentsTogether() async throws {
        let f = try await makeFixture([
            chapter("01-风起", track: 1, file: "a"), chapter("纸灯记", track: 2, file: "b"), chapter("纸灯记", track: 3, file: "3"),
        ])
        start(f.songs[2], in: f)
        XCTAssertEqual(f.lockScreen, ["纸灯记", SpokenWordNaming.numbered(3)])
        let bookID = try XCTUnwrap(f.player.currentBookID)
        let orders = SpokenWordChapterOrderStore.shared
        addTeardownBlock { @MainActor in orders.update(bookID) { $0 = .default } }
        orders.saveCustomOrder([f.songs[2].id, f.songs[0].id, f.songs[1].id], for: bookID)
        let deadline = Date().addingTimeInterval(3)
        while f.lockScreen[1] == SpokenWordNaming.numbered(3),
              Date().timeIntervalSinceReferenceDate < deadline.timeIntervalSinceReferenceDate {
            try await Task.sleep(for: .milliseconds(20))
        }
        // 挪到了第一章:文件名「3」不再是它的位置,照文件名写;「01-风起」挪到第二章,序号留在名字里。
        XCTAssertEqual(f.player.spokenWordContentsRows().map(\.line), ["3", "01-风起", "b"])
        XCTAssertEqual(f.lockScreen, ["纸灯记", "3"])
    }

    func testPodcastEpisodeWritesItsShowEverywhere() async throws {
        let f = try await makeFixture([])
        var episode = chapter("03-夜航船", track: 3, file: "e", album: "夜航船", genre: "Podcast")
        episode.sourceID = PodcastPlaybackSong.sourceID
        episode.artistName = "主播甲"
        episode.albumArtistName = "主播甲"
        f.player.currentSong = episode
        f.player.updateNowPlayingInfo()
        XCTAssertEqual(f.lockScreen, ["03-夜航船", "夜航船"])
        XCTAssertNil(f.player.audiobookNowPlayingPresentation)
        XCTAssertEqual(SpokenWordPlayerText.author(f.player), "夜航船")
        // 主持人没有丢,节目名也不写两遍:专辑那一格和小组件的第三行写主持人。
        XCTAssertEqual(f.remote.nowPlayingInfo?[MPMediaItemPropertyAlbumTitle] as? String, "主播甲")
        let watch = WatchSessionBridge.text(for: episode, player: f.player, library: f.library)
        XCTAssertEqual([watch.title, watch.artist, watch.album], ["03-夜航船", "夜航船", "主播甲"])
        XCTAssertEqual(f.player.widgetSpokenWordInfo()?.bookTitle, "夜航船")
        XCTAssertEqual(f.player.widgetSpokenWordInfo()?.bookAuthor, "主播甲")
        // 主持人就是节目名时那一格空着。
        episode.id = UUID().uuidString
        episode.artistName = "夜航船"
        f.player.currentSong = episode
        f.player.updateNowPlayingInfo()
        XCTAssertEqual(f.lockScreen, ["03-夜航船", "夜航船"])
        XCTAssertEqual(f.remote.nowPlayingInfo?[MPMediaItemPropertyAlbumTitle] as? String, "")
        XCTAssertEqual(WatchSessionBridge.text(for: episode, player: f.player, library: f.library).album, "")
    }

    func testMusicIsWrittenAsBefore() async throws {
        let song = chapter("01-纸船", track: 1, file: "", album: "河岸", genre: "Pop", path: "/Music/河岸/01.mp3")
        let f = try await makeFixture([song])
        start(song, in: f)
        XCTAssertEqual(f.lockScreen, ["01-纸船", "演播甲"])
        XCTAssertNil(f.player.spokenWordNames)
        XCTAssertEqual(f.player.nowPlayingItemText.title, "01-纸船")
        XCTAssertEqual(f.player.spokenWordQueueTitle(for: song, besideNumber: 1), "01-纸船")
        XCTAssertEqual(f.player.queueTitle(for: song, ordinal: 1), "1. 01-纸船")
        let watch = WatchSessionBridge.text(for: song, player: f.player, library: f.library)
        XCTAssertEqual([watch.title, watch.artist, watch.album], ["01-纸船", "演播甲", "河岸"])
    }
}
#endif
