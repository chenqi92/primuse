#if os(tvOS)
import Foundation
import MediaPlayer
import Observation
import os
import PrimuseKit
import XCTest
@testable import PrimuseTV

/// 电视的播放页、目录、队列、书架和系统「正在播放」写的是同一个章节名。
extension TVLibraryStateTests {
    @MainActor
    func testBookChapterNamesAgreeAcrossThePlayerContentsQueueAndSystem() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let files = [("01-风起", "a"), ("纸灯记", "02-河岸来信"), ("《纸灯记》第3章 归途", "c")]
        let chapters = files.enumerated().map { offset, file in
            Song(
                id: "names-\(fixture.source.id)-\(offset + 1)", title: file.0, albumTitle: "【演播甲】纸灯记",
                artistName: "演播甲", albumArtistName: "刘示文", trackNumber: offset + 1, duration: 600,
                fileFormat: .mp3, filePath: "/Books/纸灯记/\(file.1).mp3", sourceID: fixture.source.id, genre: "Audiobook"
            )
        }
        fixture.library.addSongs(chapters)
        await fixture.library.waitForPendingIndex()
        let store = fixture.store()
        store.reload(reloadLibrary: false, migrateLegacyIDs: false)
        await fixture.library.waitForCatalogMirror()
        XCTAssertTrue(store.playSpokenWordBook(songIDs: chapters.map(\.id), startingAt: chapters[1].id))
        defer {
            store.engine.stop()
            for chapter in chapters { SpokenWordStore.shared.clearPosition(forSongID: chapter.id) }
        }

        let row = try XCTUnwrap(store.spokenWordContentsRows().first(where: \.isCurrent))
        XCTAssertEqual(row.line, "2. 河岸来信")
        XCTAssertEqual(TVSpokenWordText.bookTitle(store), "纸灯记")
        XCTAssertEqual(TVSpokenWordText.partTitle(store), row.line)
        XCTAssertEqual(TVSpokenWordText.author(store), "刘示文")
        // 侧栏一选中就写章节名,不等地址解析好;系统「正在播放」和队列也是它。
        XCTAssertEqual(store.nowPlayingItemText.title, row.line)
        let system = store.engine.systemText(title: "标签", artist: "标签", album: "标签")
        XCTAssertEqual([system.title, system.artist, system.album], ["纸灯记", row.line, "纸灯记"])
        XCTAssertEqual(store.nowPlayingItemText.subtitle, "纸灯记")
        XCTAssertEqual(store.nowPlayingItemText.detail, "刘示文")
        XCTAssertEqual(
            chapters.map { store.queueTitle(forSongID: $0.id, title: $0.title, chapters: store.spokenWordChapterNames) },
            ["1. 风起", "2. 河岸来信", "第3章 归途"]
        )
        let book = try XCTUnwrap(store.currentSpokenWordBook)
        let namer = store.spokenWordChapterNamer(for: book)
        XCTAssertEqual(
            book.items.enumerated().map { namer.name(of: $0.element, number: $0.offset + 1).title },
            store.spokenWordContentsRows().map(\.title)
        )

        // 改了章节名,正在放的这一条跟着换;没变就不重发。
        fixture.library.saveGeneratedChapterRecord(.init(
            id: chapters[1].id, chapters: [.init(startTime: 0, title: "二、海边的灯塔")],
            transcriptFingerprint: "text", providerName: "Local"
        ))
        store.republishSpokenWordNamesIfChanged()
        XCTAssertEqual(TVSpokenWordText.partTitle(store), "二、海边的灯塔")
        XCTAssertEqual(store.nowPlayingItemText.title, "二、海边的灯塔")
        XCTAssertEqual(
            MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtist] as? String, "二、海边的灯塔"
        )
    }

    /// 睡眠定时、队列和书架卡片一秒跟着播放头重画四次的话,上千章的书每次都要把队列逐条查一遍目录。
    @MainActor
    func testListsOfChaptersDoNotFollowThePlaybackClock() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let chapters = (1...3).map { (number: Int) in
            Song(
                id: "clock-\(fixture.source.id)-\(number)", title: "0\(number)-第\(number)夜", albumTitle: "【演播甲】纸灯记",
                artistName: "演播甲", albumArtistName: "刘示文", trackNumber: number, duration: 600,
                fileFormat: .mp3, filePath: "/Books/纸灯记/\(number).mp3", sourceID: fixture.source.id, genre: "Audiobook"
            )
        }
        fixture.library.addSongs(chapters)
        await fixture.library.waitForPendingIndex()
        let store = fixture.store()
        store.reload(reloadLibrary: false, migrateLegacyIDs: false)
        await fixture.library.waitForCatalogMirror()
        XCTAssertTrue(store.playSpokenWordBook(songIDs: chapters.map(\.id), startingAt: chapters[1].id))
        defer {
            store.engine.stop()
            for chapter in chapters { SpokenWordStore.shared.clearPosition(forSongID: chapter.id) }
        }
        XCTAssertEqual(store.sleepChapterChoices.map(\.title), ["2. 第2夜", "3. 第3夜"])

        let woken = OSAllocatedUnfairLock(initialState: false)
        func watch(_ read: () -> Void) {
            woken.withLock { $0 = false }
            withObservationTracking(read) { woken.withLock { $0 = true } }
        }
        let reads: [(name: String, read: () -> Void)] = [
            ("sleep chapters", { _ = store.sleepChapterChoices }),
            ("queue title", {
                _ = store.queueTitle(forSongID: chapters[1].id, title: "", chapters: store.spokenWordChapterNames)
            }),
            ("sidebar, options and shelf card", { _ = store.nowPlayingItemText }),
        ]
        var second = 30.0
        for (name, read) in reads {
            watch(read)
            store.engine.seek(to: second)
            XCTAssertEqual(store.currentTime, second)
            XCTAssertFalse(woken.withLock { $0 }, "\(name) must not be rebuilt by the clock")
            second += 30
        }
        // 播放页自己要跟着播放头走:这个检查真的认得出钟在走。
        watch { _ = store.spokenWordNames }
        store.engine.seek(to: second)
        XCTAssertTrue(woken.withLock { $0 })
        // 名字真的变了时这些地方照样换。
        watch { _ = store.sleepChapterChoices }
        fixture.library.saveGeneratedChapterRecord(.init(
            id: chapters[1].id, chapters: [.init(startTime: 0, title: "二、海边的灯塔")],
            transcriptFingerprint: "text", providerName: "Local"
        ))
        store.republishSpokenWordNamesIfChanged()
        XCTAssertTrue(woken.withLock { $0 })
        XCTAssertEqual(store.sleepChapterChoices.first?.title, "二、海边的灯塔")
    }

    @MainActor
    func testOneFileBookIsWrittenTheSameInTheSleepListAndTheSystem() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let whole = Song(
            id: "whole-\(fixture.source.id)", title: "【演播甲】纸灯记", albumTitle: "【演播甲】纸灯记", artistName: "演播甲",
            albumArtistName: "刘示文", duration: 600, fileFormat: .mp3, filePath: "/Books/纸灯记.mp3",
            sourceID: fixture.source.id, genre: "Audiobook"
        )
        fixture.library.addSongs([whole])
        await fixture.library.waitForPendingIndex()
        let store = fixture.store()
        store.reload(reloadLibrary: false, migrateLegacyIDs: false)
        await fixture.library.waitForCatalogMirror()
        XCTAssertTrue(store.playSpokenWordBook(songIDs: [whole.id], startingAt: whole.id))
        defer {
            store.engine.stop()
            SpokenWordStore.shared.clearPosition(forSongID: whole.id)
        }
        XCTAssertEqual(store.sleepChapterChoices.map(\.title), ["纸灯记"])
        XCTAssertEqual(store.queueTitle(forSongID: whole.id, title: whole.title, chapters: nil), "纸灯记")
        let system = store.engine.systemText(title: "标签", artist: "标签", album: "标签")
        XCTAssertEqual([system.title, system.artist, system.album], ["纸灯记", "刘示文", "纸灯记"])
        XCTAssertEqual(store.nowPlayingItemText.detail, "演播甲")
    }

    /// 节目名写在歌手那一格,专辑那一格写主持人,不把节目名写两遍。
    @MainActor
    func testPodcastKeepsItsHostWhereTheAlbumGoes() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let source = MusicSource(name: "Fixture ABS", type: .audiobookshelf)
        try fixture.sources.addDurably(source)
        let episode = Song(
            id: "host-\(source.id)", title: "第1期 夜航", albumTitle: "夜航船", artistName: "主播甲", duration: 600,
            fileFormat: .mp3,
            filePath: AudiobookshelfAPIProtocol.trackPath(itemID: "show", kind: .episode(id: "a"), fileExtension: "mp3"),
            sourceID: source.id, genre: "Technology"
        )
        // 真实曲库里由来源的文件夹标签认出播客;这个来源没进共用的标签,直接把这一集标成播客。
        SpokenWordStore.shared.setKind(.podcast, forSongIDs: [episode.id])
        fixture.library.addSongs([episode])
        await fixture.library.waitForPendingIndex()
        let store = fixture.store()
        store.reload(reloadLibrary: false, migrateLegacyIDs: false)
        await fixture.library.waitForCatalogMirror()
        XCTAssertTrue(store.playSpokenWordBook(songIDs: [episode.id], startingAt: episode.id))
        defer {
            store.engine.stop()
            SpokenWordStore.shared.clearPosition(forSongID: episode.id)
            SpokenWordStore.shared.setKind(nil, forSongIDs: [episode.id])
        }
        XCTAssertTrue(store.currentItemIsPodcast)
        let system = store.engine.systemText(title: "标签", artist: "标签", album: "标签")
        XCTAssertEqual([system.title, system.artist, system.album], ["第1期 夜航", "夜航船", "主播甲"])
        XCTAssertEqual(store.nowPlayingItemText.title, "第1期 夜航")
        XCTAssertEqual(store.nowPlayingItemText.subtitle, "夜航船")
        XCTAssertEqual(store.nowPlayingItemText.detail, "主播甲")
    }

    @MainActor
    func testShelfCardWritesTheChapterItContinuesFrom() throws {
        let songs = [("01-风起", "a"), ("纸灯记", "02-河岸来信")].enumerated().map { offset, file in
            Song(
                id: "card-\(offset + 1)", title: file.0, albumTitle: "【演播甲】纸灯记", artistName: "演播甲",
                albumArtistName: "刘示文", trackNumber: offset + 1, duration: 600, fileFormat: .mp3,
                filePath: "/Books/纸灯记/\(file.1).mp3", sourceID: "card-books", genre: "Audiobook"
            )
        }
        let book = try XCTUnwrap(SpokenWordBookGrouping.books(from: [
            SpokenWordBookItem(song: songs[0], finishedAt: Date(timeIntervalSince1970: 1_700_000_000)),
            SpokenWordBookItem(song: songs[1], position: 60, positionUpdatedAt: Date(timeIntervalSince1970: 1_700_000_100)),
        ]).first)
        let card = TVSpokenWordShelfItem(book)
        XCTAssertEqual(card.title, "纸灯记")
        XCTAssertEqual(card.author, "刘示文")
        XCTAssertEqual(card.resumeTitle, "2. 河岸来信")
        // 书架照标签里的书名排,和手机同一个先后;Siri 两种叫法都认。
        XCTAssertEqual(card.taggedTitle, "【演播甲】纸灯记")
        let siri = try XCTUnwrap(SiriListeningCatalog.namedItems(books: [card]).first)
        XCTAssertEqual(siri.name, "纸灯记")
        XCTAssertTrue(siri.aliases.contains("【演播甲】纸灯记"))
        // 本机播客节目照它自己的名字。
        let show = TVSpokenWordShelfItem(book, isPodcast: true)
        XCTAssertEqual(show.title, "【演播甲】纸灯记")
        XCTAssertEqual(show.resumeTitle, "纸灯记")
    }
}
#endif
