#if os(tvOS)
import Foundation
import PrimuseKit
import SwiftUI
import UIKit
import XCTest
@testable import PrimuseTV

/// 冷启动时从主线程挪出去的目录读:Top Shelf 的书与专辑、首页的曲库概况、首页「最近添加」「为你推荐」两排与专辑卡片
/// 借封面的那首、首页「喜欢的专辑」、串烧键要的首数、顶栏「有声」与播客页要的两项。主线程外读到的与原来在主线程上
/// 同步读的一样,目录变了先给上一份、新的落地再换。
@MainActor
final class TVStartupOffMainReadTests: XCTestCase {
    private static let sourceID = "tv-offmain-source"

    struct Fixture {
        let library: MusicLibrary
        let store: TVStore
        let directory: URL
        let defaults: UserDefaults
        let cleanup: () -> Void
    }

    func makeFixture(songs: [Song]) async throws -> Fixture {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TVStartupOffMainReadTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let defaultsName = "TVStartupOffMainReadTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        let sources = SourcesStore(storageDirectoryURL: directory)
        try sources.addDurably(MusicSource(id: Self.sourceID, name: "Fixture", type: .local))
        let library = MusicLibrary(
            storageDirectory: directory,
            deferredMaintenanceAllowed: { true },
            catalogMirroring: .enabled(startDelay: .zero)
        )
        library.addSongs(songs, affectedSourceIDs: [Self.sourceID])
        await library.waitForPendingIndex()
        await library.waitForCatalogMirror()
        XCTAssertEqual(library.catalogHost?.revisions.isReadable, true)
        let store = TVStore(
            sourcesStore: sources, library: library, defaults: defaults,
            sessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json"))
        )
        let catalog = store.caughtUpCatalog?.live
        return Fixture(library: library, store: store, directory: directory, defaults: defaults) {
            catalog?.close()
            defaults.removePersistentDomain(forName: defaultsName)
            try? FileManager.default.removeItem(at: directory)
        }
    }

    /// 每张专辑一位艺人、四首歌(同名专辑不同艺人会被合并成一张,专辑数随分组整理变,这里不要它)。
    func musicSongs(_ count: Int, prefix: String = "music") -> [Song] {
        (0..<count).map { index in
            Song(
                id: "\(prefix)-\(index)", title: "Track \(index)", albumTitle: "Album \(index / 4)",
                artistName: "Artist \(index / 4)", albumArtistName: "Artist \(index / 4)", trackNumber: index % 4 + 1,
                duration: 200, fileFormat: .flac, filePath: "/Music/\(prefix)/\(index).flac", sourceID: Self.sourceID,
                dateAdded: Date(timeIntervalSince1970: 1_790_000_000 + Double(index) * 3_600)
            )
        }
    }

    /// 每张专辑一位艺人、四首歌,一张比一张加得晚:第一首没有封面,其余三首各有一张(卡片借的是第二首)。
    /// `external` 里的几张是外部的歌(「最近添加」默认不放)。
    private func albumSongs(_ albumCount: Int, external: Set<Int> = []) -> [Song] {
        (0..<albumCount).flatMap { album in
            (1...4).map { track in
                Song(
                    id: "album-\(album)-\(track)", title: "Track \(track)", albumTitle: "Album \(album)",
                    artistName: "Artist \(album)", albumArtistName: "Artist \(album)", trackNumber: track, duration: 200,
                    fileFormat: .flac, filePath: "/Albums/\(album)/\(track).flac", sourceID: Self.sourceID,
                    dateAdded: Date(timeIntervalSince1970: 1_790_000_000 + Double(album) * 86_400),
                    coverArtFileName: track == 1 ? nil : "cover-\(album)-\(track).jpg",
                    isExternal: external.contains(album) ? true : nil
                )
            }
        }
    }

    private func chapters(book: String, count: Int) -> [Song] {
        (1...count).map { number in
            Song(
                id: "\(book)-\(number)", title: "Chapter \(number)", albumTitle: book, artistName: "Reader",
                albumArtistName: "Author \(book)", trackNumber: number, duration: 600, fileFormat: .mp3,
                filePath: "/Books/\(book)/\(number).mp3", sourceID: Self.sourceID, genre: "Audiobook"
            )
        }
    }

    private func item(_ id: String, book: String, track: Int, position: TimeInterval? = nil, at date: Date? = nil,
                      finished: Date? = nil) -> SpokenWordBookItem {
        SpokenWordBookItem(
            id: id, title: "Chapter \(track)", albumTitle: book, albumArtist: "Author", artist: "Reader",
            trackNumber: track, duration: 600, fileName: "/Books/\(book)/\(track).mp3", sourceID: "src",
            position: position, positionUpdatedAt: date, finishedAt: finished
        )
    }

    /// 上架规则与原来的一样:正在放的那本在前,其余在听的按最近听过、同一时刻按 id;没开始、听完、归档的不上;至多 8 本。
    func testTopShelfListeningBooksKeepTheOrderAndFilters() throws {
        let early = Date(timeIntervalSince1970: 1_790_000_000)
        let late = early.addingTimeInterval(600)
        let items = [
            item("a1", book: "Alpha", track: 1, position: 30, at: early), item("a2", book: "Alpha", track: 2),
            item("b1", book: "Beta", track: 1, position: 60, at: late),
            item("c1", book: "Gamma", track: 1),
            item("d1", book: "Delta", track: 1, finished: late),
            item("e1", book: "Epsilon", track: 1, position: 90, at: late),
            item("f1", book: "Zeta", track: 1, position: 10, at: early),
        ]
        let books = SpokenWordBookGrouping.books(from: items)
        XCTAssertEqual(books.count, 6)
        // 书 id 由分组规则给出,按书里的章节找。
        func id(_ itemID: String) throws -> String {
            try XCTUnwrap(books.first { $0.items.contains { $0.id == itemID } }?.id)
        }
        let listening = TVTopShelfBooks.listening(
            books, currentBookID: try id("c1"), archivedBookIDs: [try id("e1")]
        )
        let tied = try [id("a1"), id("f1")].sorted()
        XCTAssertEqual(listening.map(\.id), try [id("c1"), id("b1")] + tied)
        XCTAssertEqual(TVTopShelfBooks.listening(books, currentBookID: nil, archivedBookIDs: [], limit: 2).map(\.id),
                       try [id("b1"), id("e1")].sorted())
    }

    /// Top Shelf 主线程外读到的书、封面那一章、最近添加的专辑,与原来主线程上那一路(整份章节分书、按 id 读封面、
    /// 同步读最近添加)一样;依据(进度)一变就重读。
    func testTopShelfLibraryContentMatchesTheMainThreadPath() async throws {
        let first = chapters(book: "First Book", count: 3)
        let second = chapters(book: "Second Book", count: 2)
        let fixture = try await makeFixture(songs: first + second + musicSongs(10))
        defer { fixture.cleanup() }
        let library = fixture.library
        let store = fixture.store
        let progress = SpokenWordStore.shared
        defer { (first + second).forEach { progress.clearPosition(forSongID: $0.id) } }
        progress.rememberPosition(120, duration: 600, forSongID: first[1].id)

        func mainThreadBooks() -> [SpokenWordBook] {
            let books = SpokenWordBookGrouping.books(from: (first + second).map { song in
                let state = progress.progress(forSongID: song.id)
                return SpokenWordBookItem(song: song).replacingProgress(state, songHasDuration: true)
            })
            return TVTopShelfBooks.listening(books, currentBookID: nil, archivedBookIDs: progress.archivedBookIDs)
        }

        let expected = mainThreadBooks()
        XCTAssertEqual(expected.count, 1)
        let content = await store.topShelfLibraryContent(currentBookID: nil)
        XCTAssertEqual(content.books, expected)
        XCTAssertEqual(
            content.books.map { content.covers[$0.id]?.id },
            expected.map { library.song(id: $0.resumeItemID ?? $0.items.first?.id ?? "")?.id }
        )
        XCTAssertEqual(content.covers[expected[0].id]?.id, first[1].id, "the cover is the chapter being listened to")
        let albums = store.recentlyAddedAlbums.map(\.id)
        XCTAssertFalse(albums.isEmpty)
        XCTAssertEqual(content.albums.map(\.id), albums)

        progress.rememberPosition(200, duration: 600, forSongID: second[0].id)
        let updated = await store.topShelfLibraryContent(currentBookID: nil)
        let updatedExpected = mainThreadBooks()
        XCTAssertEqual(updatedExpected.count, 2)
        XCTAssertEqual(updated.books, updatedExpected)
        await library.stopCatalogMirror()
    }

    /// Top Shelf 只需要有进度的单集，后台读与同步读都能找到这些单集所属的节目。
    func testLocalPodcastShowsReadOffTheMainMatchTheSynchronousLookup() async throws {
        let episodes = (1...3).map { number in
            Song(
                id: "pod-\(number)", title: "Episode \(number)", albumTitle: "Syn Weekly", artistName: "Host",
                trackNumber: number, duration: 1_800, fileFormat: .mp3, filePath: "/Podcasts/Syn/\(number).mp3",
                sourceID: Self.sourceID, genre: "Podcast"
            )
        }
        let fixture = try await makeFixture(songs: episodes + musicSongs(6))
        defer { fixture.cleanup() }
        let store = fixture.store
        let progress = SpokenWordStore.shared
        defer { episodes.forEach { progress.clearPosition(forSongID: $0.id) } }
        progress.rememberPosition(300, duration: 1_800, forSongID: episodes[1].id)

        let synchronous = store.topShelfPodcastShowIDs()
        XCTAssertEqual(Set(synchronous.keys), [episodes[1].id])
        let offTheMain = await store.localPodcastShowIDsOffTheMain()
        XCTAssertEqual(offTheMain, synchronous)
        let drafts = store.topShelfPodcastDrafts(podcastShows: offTheMain)
        XCTAssertEqual(drafts.map(\.id), [episodes[1].id])
        let synchronousDrafts = store.topShelfPodcastDrafts()
        XCTAssertEqual(drafts.map(\.id), synchronousDrafts.map(\.id))
        XCTAssertEqual(drafts.map(\.title), synchronousDrafts.map(\.title))
        XCTAssertEqual(drafts.map(\.playbackProgress), synchronousDrafts.map(\.playbackProgress))
        await fixture.library.stopCatalogMirror()
    }

    private func showBookShelf(_ fixture: Fixture) throws -> () -> Void {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: TVSpokenWordView()
            .environment(fixture.store).environment(TVThemeState.shared).environment(TVAppearanceState(defaults: fixture.defaults)))
        window.makeKeyAndVisible()
        return {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
        }
    }

    func testShelfAndPlaybackReachBooksBeyondTheChapterWindow() async throws {
        let firstTen = (1...10).flatMap { chapters(book: "Volume \($0)", count: 490) }
        let split = chapters(book: "Volume 11", count: 160)
        let later = (12...211).flatMap { chapters(book: "Volume \($0)", count: 2) }
        let fixture = try await makeFixture(songs: firstTen + split + later)
        defer { fixture.cleanup() }
        let store = fixture.store
        let progress = SpokenWordStore.shared
        let last = try XCTUnwrap(later.last)
        progress.rememberPosition(120, duration: 600, forSongID: last.id)
        defer { progress.clearPosition(forSongID: last.id) }
        let shelf = store.spokenWordShelf(.books)
        let dismiss = try showBookShelf(fixture)
        defer { dismiss() }

        // 首屏和进度变化都由页面自己触发读取，避免手动刷新掩盖页面漏订阅的问题。
        func waitForShelf() async throws {
            let deadline = ContinuousClock.now + .seconds(10)
            while shelf.preparedInputs?.storeRevision != progress.revision, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(shelf.preparedInputs?.storeRevision, progress.revision)
        }
        try await waitForShelf()
        XCTAssertEqual(shelf.books.count, 211)
        XCTAssertEqual(shelf.books.first { $0.title == "Volume 11" }?.chapterCount, split.count)
        XCTAssertEqual(shelf.books.first?.resumeItemID, last.id)
        let id = try XCTUnwrap(store.spokenWordBookID(forSongID: last.id))
        let lastCard = try XCTUnwrap(shelf.books.first)
        XCTAssertEqual(lastCard.id, id)
        let details = await store.loadSpokenWordBook(lastCard, kind: .books)
        XCTAssertEqual(details?.items.map(\.id), later.suffix(2).map(\.id))
        XCTAssertEqual(store.spokenWordPlaybackBook(id: id, kind: .books).book, details)
        let other = later[later.count - 2]
        let otherProgress = SpokenWordStore(storeURL: fixture.directory.appendingPathComponent("other-progress.json"))
        defer { otherProgress.persistLocally() }
        let heard = TVServerSpokenWordProgress(position: 600, duration: 600, isFinished: true, updatedAt: Date())
        await store.adoptServerSpokenWordBookProgress(
            [last.filePath: heard, other.filePath: heard, split[0].filePath: heard],
            around: last, store: otherProgress, isCurrent: { true }
        )
        XCTAssertEqual(otherProgress.finishedAt, [other.id: heard.updatedAt])
        progress.clearPosition(forSongID: last.id)
        progress.rememberPosition(120, duration: 600, forSongID: split[159].id)
        defer { progress.clearPosition(forSongID: split[159].id) }
        try await waitForShelf()
        XCTAssertEqual(shelf.books.first?.resumeItemID, split[159].id)
        XCTAssertFalse(try XCTUnwrap(shelf.books.first { $0.id == id }).isInProgress)
        let splitCard = try XCTUnwrap(shelf.books.first)
        let splitDetails = await store.loadSpokenWordBook(splitCard, kind: .books)
        XCTAssertEqual(splitDetails?.items.map(\.id), split.map(\.id))
        await fixture.library.stopCatalogMirror()
    }

    func testLocalPodcastShelfAndResumeReachShowsBeyondTheEpisodeWindow() async throws {
        let later = (1...3).map { (number: Int) in
            Song(
                id: "late-\(number)", title: "Episode \(number)", albumTitle: "Late Show", artistName: "Host",
                trackNumber: number, duration: 900, fileFormat: .mp3, filePath: "/Podcasts/Late/\(number).mp3",
                sourceID: Self.sourceID, genre: "Podcast"
            )
        }
        let fixture = try await makeFixture(songs: podcastEpisodes(LibraryScale.maxMaterializedRows) + later)
        defer { fixture.cleanup() }
        let store = fixture.store
        let progress = SpokenWordStore.shared
        progress.rememberPosition(120, duration: 900, forSongID: later[1].id)
        defer { progress.clearPosition(forSongID: later[1].id) }
        let shelf = store.spokenWordShelf(.localPodcasts)
        await shelf.refresh(.localPodcasts, in: fixture.library)
        XCTAssertEqual(shelf.books.count, 2)
        XCTAssertEqual(shelf.books.first?.resumeItemID, later[1].id)
        let id = try XCTUnwrap(fixture.library.localPodcastShowID(forSongID: later[1].id))
        let card = try XCTUnwrap(shelf.books.first)
        XCTAssertEqual(card.id, id)
        let show = await store.loadSpokenWordBook(card, kind: .localPodcasts)
        XCTAssertEqual(show?.items.map(\.id), later.map(\.id))
        XCTAssertEqual(store.localPodcastQueue(showID: id, from: later[1].id).first, later[1].id)
        XCTAssertTrue(SiriPodcastShow.catalog(subscriptions: [], libraryShows: shelf.books).contains {
            SiriPodcastShow.libraryID(for: $0.id) == id
        })
        let placements = await store.localPodcastShowIDsOffTheMain()
        XCTAssertEqual(store.topShelfPodcastDrafts(podcastShows: placements).map(\.id), [later[1].id])
        await fixture.library.stopCatalogMirror()
    }

    func testServerBookScanCoalescesListeningUpdatesAndKeepsNewerLocalProgress() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let progress = SpokenWordStore(storeURL: url)
        progress.rememberPosition(150, duration: 600, forSongID: "local")
        let local = try XCTUnwrap(progress.position(forSongID: "local"))
        let revision = progress.revision
        let stamp = local.updatedAt.addingTimeInterval(-10_000)
        let count = 5_200
        var records: [SpokenWordStore.ServerProgress] = (0..<count).map { index in
            ("chapter-\(index)", 0, 600, true, stamp.addingTimeInterval(Double(index)))
        }
        records.append(("local", 0, 600, true, stamp))
        records.append(("resume", 175, 600, false, stamp))
        let start = ContinuousClock.now
        await TVSourceScanner.adoptListeningProgress(records, service: "Fixture", store: progress)
        let updates = progress.revision - revision
        print("TV book rescan progress=\(records.count) elapsed=\(ContinuousClock.now - start) notifications=\(updates)")
        XCTAssertGreaterThan(updates, 0)
        XCTAssertLessThan(updates, 100)
        XCTAssertEqual(progress.position(forSongID: "local"), local)
        XCTAssertNil(progress.remoteListeningChange(forSongID: "local"))
        XCTAssertEqual(progress.finishedAt.count, count)
        XCTAssertNotNil(progress.finishedAt["chapter-0"])
        XCTAssertNotNil(progress.finishedAt["chapter-\(count - 1)"])
        XCTAssertEqual(progress.position(forSongID: "resume")?.position, 175)
        await TVSourceScanner.adoptListeningProgress(records, service: "Fixture", store: progress)
        XCTAssertEqual(progress.revision, revision + updates, "再次同步不应重复发布已经保存的章节")
        XCTAssertFalse(progress.adoptServerProgress(songID: "resume", position: 175, duration: 600,
                                                    isFinished: false, updatedAt: stamp))
        XCTAssertTrue(progress.adoptServerProgress(songID: "local", position: 150, duration: 600,
                                                   isFinished: false, updatedAt: local.updatedAt))
        XCTAssertEqual(progress.revision, revision + updates)
        progress.persistLocally()
        let reloaded = SpokenWordStore(storeURL: url)
        XCTAssertEqual(reloaded.remoteListeningChange(forSongID: "local"), local.updatedAt)
        XCTAssertEqual(reloaded.position(forSongID: "resume")?.position, 175)
        let boundary: [SpokenWordStore.ServerProgress] = [("resume", 0, 600, false, stamp.addingTimeInterval(1))]
        await TVSourceScanner.adoptListeningProgress(boundary, service: "Audiobookshelf", store: reloaded)
        XCTAssertEqual(reloaded.position(forSongID: "resume")?.position, 0)
    }

    private struct BookDirectories: TVDirectoryLister {
        let files: [String: [TVDirEntry]]
        func list(_ path: String) async throws -> [TVDirEntry] {
            if path == "/Books" {
                return files.keys.sorted().map {
                    TVDirEntry(name: ($0 as NSString).lastPathComponent, isDir: true, size: 0, path: $0)
                }
            }
            return files[path] ?? []
        }
    }

    #if DEBUG
    func testLargeSpokenWordRescanDoesNotReadSourceRowsOnMain() async throws {
        try await checkLargeRescan(addedBooks: 0)
    }

    func testLargeSpokenWordScanPublishesNewChaptersWithoutReadingTheSourceOnMain() async throws {
        try await checkLargeRescan(addedBooks: 2)
    }

    private func checkLargeRescan(addedBooks: Int) async throws {
        let source = MusicSource(id: Self.sourceID, name: "Fixture", type: .local)
        var files: [String: [TVDirEntry]] = [:]
        var chapters: [Song] = []
        for book in 1...(26 + addedBooks) {
            let path = "/Books/Book \(book)"
            for number in 1...200 {
                let name = "Chapter \(number)." + (book > 26 ? "m4b" : "mp3")
                let entry = TVDirEntry(name: name, isDir: false, size: 1000, path: path + "/" + name, revision: "1")
                files[path, default: []].append(entry)
                var song = TVSourceScanner.makeSong(entry: entry, source: source)
                song.genre = "Audiobook"
                song.duration = 600
                chapters.append(song)
            }
        }
        let storedCount = 26 * 200
        let fixture = try await makeFixture(songs: Array(chapters.prefix(storedCount)))
        defer { fixture.cleanup() }
        let store = fixture.store
        let shelf = store.spokenWordShelf(.books)
        await shelf.refresh(.books, in: fixture.library)
        XCTAssertEqual(shelf.books.count, 26)
        var last = ContinuousClock.now
        var maxGap = Duration.zero
        var slowestAt = 0
        let pulse = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(10))
                let now = ContinuousClock.now
                if now - last > maxGap {
                    maxGap = now - last
                    slowestAt = store.scanner.indexed
                }
                last = now
            }
        }
        defer { pulse.cancel() }
        // 首次挂载窗口与扫描分开计时，扫描返回后继续覆盖书架收到更新的这一帧。
        let dismiss = addedBooks > 0 ? try showBookShelf(fixture) : nil
        defer { dismiss?() }
        if dismiss != nil { try await Task.sleep(for: .milliseconds(600)) }
        let opening = maxGap
        let started = ContinuousClock.now
        last = started
        maxGap = .zero
        LibraryCatalog.mainThreadPooledStatementsForTesting = []
        defer { LibraryCatalog.mainThreadPooledStatementsForTesting = nil }
        let admitted = await store.runScan(source: source, lister: BookDirectories(files: files), dirs: ["/Books"])
        let elapsed = ContinuousClock.now - started
        let duringScan = maxGap
        let indexed = slowestAt
        last = .now
        maxGap = .zero
        let folderSongs = await store.folderMarkSongs(sourceID: source.id)
        let reads = LibraryCatalog.mainThreadPooledStatementsForTesting ?? []
        let rows = reads.filter { $0.contains("filePath") || $0.contains("SELECT s.rowid, s.id") || $0.contains("SELECT song.rowid, song.id") }
        XCTAssertTrue(admitted)
        XCTAssertEqual(store.scanner.phase, .done)
        XCTAssertEqual(store.scanUnchangedSkippedCount, storedCount)
        XCTAssertTrue(rows.isEmpty, "Unexpected source read on the UI thread: \(rows.first ?? "")")
        LibraryCatalog.mainThreadPooledStatementsForTesting = nil
        if addedBooks > 0 {
            let until = ContinuousClock.now + .seconds(10)
            while shelf.books.count < 26 + addedBooks, ContinuousClock.now < until {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(shelf.books.count, 26 + addedBooks)
            XCTAssertEqual(shelf.books.reduce(0) { $0 + $1.chapterCount }, chapters.count)
            try await Task.sleep(for: .milliseconds(100))
        }
        pulse.cancel()
        await pulse.value
        print("TV book rescan rows=\(chapters.count) elapsed=\(elapsed) opening=\(opening) maxPulseGap=\(duringScan) indexed=\(indexed) after=\(maxGap) mainReads=\(reads.count) sourceReads=\(rows.count)")
        XCTAssertEqual(folderSongs?.map(\.id), fixture.library.sourceVisibleSongs(source.id).map(\.id))
        XCTAssertEqual(store.sourceSongCount(source.id), chapters.count)
        XCTAssertEqual(fixture.library.storedSong(id: chapters[storedCount - 1].id)?.duration, 600)
        XCTAssertNotNil(fixture.library.storedSong(id: try XCTUnwrap(chapters.last).id))
        await fixture.library.stopCatalogMirror()
    }
    #endif

    private func answeredSummary(
        _ store: TVStore, where accept: (TVHomeLibrarySummary.Answer) -> Bool = { _ in true }
    ) async throws -> TVHomeLibrarySummary.Answer {
        for _ in 0..<500 {
            if case .answered(let answer) = store.homeLibrarySummary, accept(answer) { return answer }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("the home library summary never arrived")
        throw CancellationError()
    }

    /// 首页 body 用的曲库概况在主线程外读,得出的封面故事与同步读的那一版逐项相同;第一份没到时是「加载中」,
    /// 目录变了先给上一份,新的落地再换。
    func testHomeSummaryMatchesTheSynchronousSnapshotAndKeepsTheLastAnswer() async throws {
        let songs = musicSongs(24)
        let fixture = try await makeFixture(songs: songs)
        defer { fixture.cleanup() }
        let store = fixture.store
        XCTAssertEqual(store.homeLibrarySummary, .pending)
        XCTAssertTrue(TVHomeHeroSnapshot.current(store: store).isLoading)

        let summary = try await answeredSummary(store)
        XCTAssertEqual(summary.musicSongCount, store.musicSongCount)
        XCTAssertEqual(summary.albumCount, store.visibleAlbumCount)
        XCTAssertEqual(store.firstVisibleAlbum(leading: summary)?.id, store.firstVisibleAlbum()?.id)
        XCTAssertEqual(summary.leadingSong.map(store.songMapper.map)?.id, store.firstVisibleMusicSong()?.id)
        // 打头那张专辑的曲目一并读好(与 `songIDs(forAlbum:)` 一样);画的是专辑,不读全库总时长。
        let leadingAlbumID = try XCTUnwrap(summary.leadingAlbum?.id)
        XCTAssertEqual(summary.leadingAlbumSongIDs?.isEmpty, false)
        XCTAssertEqual(summary.leadingAlbumSongIDs, store.songIDs(forAlbum: leadingAlbumID))
        XCTAssertNil(summary.totalMusicDuration)
        let cached = TVHomeHeroSnapshot.current(store: store)
        let synchronous = TVHomeHeroSnapshot.make(store: store)
        XCTAssertFalse(cached.isLoading)
        XCTAssertTrue(cached.hasRealLibrary)
        XCTAssertEqual(cached.hasRealLibrary, store.hasRealLibrary)
        XCTAssertEqual(cached.content, synchronous.content)
        XCTAssertEqual(cached.candidateAlbum?.id, synchronous.candidateAlbum?.id)
        XCTAssertEqual(cached.candidateSongIDs, synchronous.candidateSongIDs)
        XCTAssertEqual(cached.totalSongCount, synchronous.totalSongCount)
        XCTAssertEqual(cached.albumCount, synchronous.albumCount)
        XCTAssertEqual(cached.hero.id, synchronous.hero.id)
        XCTAssertEqual(cached.heroAlbum?.id, synchronous.heroAlbum?.id)
        XCTAssertEqual(cached.heroSong?.id, synchronous.heroSong?.id)
        XCTAssertEqual(cached.facts(store: store), synchronous.facts(store: store))
        // 大封面借的那首在概况落地之前记进了备忘,与同步比出来的一样。
        let library = fixture.library
        XCTAssertEqual(
            library.memoizedScopedPreferredArtworkSong(forAlbumID: leadingAlbumID)?.id,
            library.scopedPreferredArtworkSong(forAlbumID: leadingAlbumID)?.id
        )

        let added = Song(
            id: "music-new", title: "New", albumTitle: "New Album", artistName: "New", albumArtistName: "New",
            trackNumber: 1, duration: 180, fileFormat: .flac, filePath: "/Music/new.flac", sourceID: Self.sourceID
        )
        // 按扫描的口径交这个源的整份歌(只交一首会把其余的当成没了)。
        fixture.library.addSongs(songs + [added], affectedSourceIDs: [Self.sourceID])
        await fixture.library.waitForPendingIndex()
        await fixture.library.waitForCatalogMirror()
        guard case .answered(let stale) = store.homeLibrarySummary else {
            return XCTFail("a catalog change keeps the last answer instead of going back to loading")
        }
        XCTAssertEqual(stale.musicSongCount, summary.musicSongCount)
        let fresh = try await answeredSummary(store) { $0.musicSongCount == summary.musicSongCount + 1 }
        // 不拿 `store.visibleAlbumCount` 比:它先答计数模型节流后的上一份,这一刻可能还是加歌之前的数。
        XCTAssertEqual(fresh.albumCount, summary.albumCount + 1)
        await fixture.library.stopCatalogMirror()
    }

    /// 只有歌、没有专辑:封面故事画一首歌,那一行数据的总时长取概况里主线程外读好的那一份,与同步读的一样。
    func testSongHeroTakesTheTotalDurationFromTheSummary() async throws {
        let songs = (0..<6).map { index in
            Song(id: "loose-\(index)", title: "Loose \(index)", artistName: "Solo \(index)", duration: 240,
                 fileFormat: .flac, filePath: "/Loose/\(index).flac", sourceID: Self.sourceID)
        }
        let fixture = try await makeFixture(songs: songs)
        defer { fixture.cleanup() }
        let store = fixture.store
        let summary = try await answeredSummary(store)
        XCTAssertEqual(summary.albumCount, 0)
        XCTAssertNil(summary.leadingAlbum)
        XCTAssertNil(summary.leadingAlbumSongIDs)
        let duration = try XCTUnwrap(summary.totalMusicDuration)
        XCTAssertEqual(duration, 6 * 240, accuracy: 1)
        XCTAssertEqual(duration, store.totalMusicDuration, accuracy: 0.001)
        let cached = TVHomeHeroSnapshot.current(store: store)
        let synchronous = TVHomeHeroSnapshot.make(store: store)
        XCTAssertEqual(cached.content, .song)
        XCTAssertEqual(synchronous.content, .song)
        XCTAssertEqual(cached.heroSong?.id, synchronous.heroSong?.id)
        XCTAssertEqual(cached.musicDuration, duration)
        XCTAssertEqual(cached.facts(store: store), synchronous.facts(store: store))
        await fixture.library.stopCatalogMirror()
    }

    /// 概况读不了时什么时候显示「加载中」而不同步算:只在有目录、目录还没宣布可读、曲库还在发布的那一段。
    /// 曲库发布好以后照旧同步算(「没有音乐」的空态照旧出现),没有目录、目录可读时也不走这一条。
    func testUnreadableCatalogShowsLoadingOnlyWhileTheLibraryPublishes() {
        XCTAssertTrue(TVHomeHeroSnapshot.showsLoadingWhileUnreadable(
            catalogReadable: false, libraryReady: false, preparingContent: false
        ))
        XCTAssertTrue(TVHomeHeroSnapshot.showsLoadingWhileUnreadable(
            catalogReadable: false, libraryReady: true, preparingContent: true
        ))
        XCTAssertFalse(TVHomeHeroSnapshot.showsLoadingWhileUnreadable(
            catalogReadable: false, libraryReady: true, preparingContent: false
        ))
        XCTAssertFalse(TVHomeHeroSnapshot.showsLoadingWhileUnreadable(
            catalogReadable: nil, libraryReady: false, preparingContent: false
        ))
        XCTAssertFalse(TVHomeHeroSnapshot.showsLoadingWhileUnreadable(
            catalogReadable: true, libraryReady: false, preparingContent: true
        ))
    }

    /// 首页一排专辑落到这一版目录上的答案(在主线程外读,等它落地)。
    private func landedRow(
        _ row: TVHomeAlbumRow, library: MusicLibrary, includingExternalSongs: Bool = false
    ) async throws -> TVHomeAlbumRow.Answer {
        let host = try XCTUnwrap(library.catalogHost)
        for _ in 0..<500 {
            if case .answered(let answer) = row.lookup(library: library, includingExternalSongs: includingExternalSongs),
               answer.token.songs == host.revisions.songs, answer.token.includesExternal == includingExternalSongs {
                return answer
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("the home row never landed")
        throw CancellationError()
    }

    /// 首页「最近添加」「为你推荐」两排:第一份没到之前没有专辑(不在主线程上同步读),落地的与同步读的一样(含「显示外部
    /// 专辑」);卡片借封面的那首与同步比出来的一样;目录变了先给上一份,新的落地再换。
    func testHomeAlbumRowsMatchTheSynchronousReads() async throws {
        let fixture = try await makeFixture(songs: albumSongs(16, external: [15]))
        defer { fixture.cleanup() }
        let library = fixture.library
        let store = fixture.store
        let rows = store.homeLibrarySummaryCache
        XCTAssertTrue(store.recommended.isEmpty, "cold start: the row waits for its off-main answer")
        XCTAssertTrue(store.recentlyAddedAlbumsForHome(includingExternalSongs: false).isEmpty)

        let added = try await landedRow(rows.recentlyAddedRow, library: library)
        let expectedAdded = library.recentlyAddedAlbums(limit: 12, includingExternalSongs: false).map(\.id)
        XCTAssertEqual(expectedAdded.count, 12)
        XCTAssertEqual(added.albums.map(\.id), expectedAdded)
        XCTAssertEqual(store.recentlyAddedAlbumsForHome(includingExternalSongs: false).map(\.id), expectedAdded)
        let withExternal = try await landedRow(rows.recentlyAddedRow, library: library, includingExternalSongs: true)
        let expectedWithExternal = library.recentlyAddedAlbums(limit: 12, includingExternalSongs: true).map(\.id)
        XCTAssertNotEqual(expectedWithExternal, expectedAdded, "the newest album is external")
        XCTAssertEqual(withExternal.albums.map(\.id), expectedWithExternal)
        // 换回不显示外部专辑:读回那一份。
        let switchedBack = try await landedRow(rows.recentlyAddedRow, library: library)
        XCTAssertEqual(switchedBack.albums.map(\.id), expectedAdded)

        let made = try await landedRow(rows.recommendedRow, library: library)
        let expectedMade = try await XCTUnwrap(store.readableCatalogReader).lastAlbums(count: 6).map(\.id)
        XCTAssertEqual(expectedMade.count, 6)
        XCTAssertEqual(made.albums.map(\.id), expectedMade)
        XCTAssertEqual(store.recommended.map(\.id), expectedMade)

        // 卡片借封面的那首:与同步比出来的一样(第一首没有封面,借第二首)。
        for albumID in Set(expectedAdded + expectedWithExternal + expectedMade) {
            let synchronous = library.scopedPreferredArtworkSong(forAlbumID: albumID)
            XCTAssertEqual(synchronous?.trackNumber, 2)
            XCTAssertEqual(library.memoizedScopedPreferredArtworkSong(forAlbumID: albumID)?.id, synchronous?.id)
        }

        // 加一张标题排在最后的新专辑:两排都先给上一份,新的落地再换。
        let newest = (1...2).map { (track: Int) in
            Song(id: "zz-\(track)", title: "Track \(track)", albumTitle: "Zz Newest", artistName: "Zz",
                 albumArtistName: "Zz", trackNumber: track, duration: 200, fileFormat: .flac,
                 filePath: "/Albums/zz/\(track).flac", sourceID: Self.sourceID,
                 dateAdded: Date(timeIntervalSince1970: 1_800_000_000), coverArtFileName: "cover-zz-\(track).jpg")
        }
        library.addSongs(newest, affectedSourceIDs: [Self.sourceID], pruneMissingSongs: false)
        await library.waitForPendingIndex()
        await library.waitForCatalogMirror()
        XCTAssertEqual(store.recommended.map(\.id), expectedMade, "the last answer until the new one lands")
        XCTAssertEqual(store.recentlyAddedAlbumsForHome(includingExternalSongs: false).map(\.id), expectedAdded)
        let freshMade = try await landedRow(rows.recommendedRow, library: library)
        let expectedFreshMade = try await XCTUnwrap(store.readableCatalogReader).lastAlbums(count: 6).map(\.id)
        XCTAssertEqual(freshMade.albums.map(\.id), expectedFreshMade)
        XCTAssertNotEqual(freshMade.albums.map(\.id), expectedMade)
        let freshAdded = try await landedRow(rows.recentlyAddedRow, library: library)
        XCTAssertEqual(freshAdded.albums.map(\.id), library.recentlyAddedAlbums(limit: 12, includingExternalSongs: false).map(\.id))
        XCTAssertNotEqual(freshAdded.albums.map(\.id), expectedAdded)
        await library.stopCatalogMirror()
    }

    /// 卡片借封面的那首在主线程外读好行、回到主线程比:记进备忘以后同一个令牌下直接命中、不再比,挑出来的与同步那一路
    /// (`scopedPreferredArtworkSong`)一样;读的途中曲库动过就不记。
    func testArtworkSeedPrimesTheMemoWithTheSynchronousChoice() async throws {
        let fixture = try await makeFixture(songs: albumSongs(4))
        defer { fixture.cleanup() }
        let library = fixture.library
        let host = try XCTUnwrap(library.catalogHost)
        let rowCache = host.reader.rowCache
        let albumIDs = library.recentlyAddedAlbums(limit: 12, includingExternalSongs: true).map(\.id)
        XCTAssertEqual(albumIDs.count, 4)
        func readRows() async throws -> [String: [Song]] {
            try await host.reader.read { catalog in
                try TVAlbumArtworkSongs.rows(albumIDs: albumIDs, in: catalog, rowCache: rowCache)
            }
        }
        let memo = ArtworkSongResolutionMemo()
        var planted = false
        // 夹具建好以后曲库可能还在落维护的那几笔:动过就不记,换一份再试。
        for _ in 0..<20 where !planted {
            let seed = try XCTUnwrap(TVAlbumArtworkSongs.Seed(library: library))
            let rows = try await readRows()
            XCTAssertEqual(Set(rows.keys), Set(albumIDs))
            XCTAssertTrue(rows.values.allSatisfy { $0.count == 4 })
            planted = seed.plant(rows, library: library, memo: memo)
        }
        XCTAssertTrue(planted)
        for albumID in albumIDs {
            let key = MusicLibrary.ArtworkLookupKey.album(albumID)
            let seeded = memo.song(
                for: key, revision: library.artworkLookupToken(for: key).revision,
                generation: library.songMutationGenerationForMaintenance, library: library
            ) {
                XCTFail("a planted album is answered from the memo")
                return nil
            }
            XCTAssertEqual(seeded?.id, library.scopedPreferredArtworkSong(forAlbumID: albumID)?.id)
            XCTAssertEqual(seeded?.trackNumber, 2)
        }

        let seed = try XCTUnwrap(TVAlbumArtworkSongs.Seed(library: library))
        let rows = try await readRows()
        library.albumArtworkLookupRevision &+= 1
        XCTAssertFalse(seed.plant(rows, library: library, memo: ArtworkSongResolutionMemo()), "the library moved during the read")
        await library.stopCatalogMirror()
    }

    /// 借的那首读不出封面后换的那首:主线程外读行挑出来的与同步那一路一样,有封面的几首试完了两边都是没有。
    func testAlternateArtworkSongMatchesTheSynchronousChoice() async throws {
        let fixture = try await makeFixture(songs: albumSongs(2))
        defer { fixture.cleanup() }
        let library = fixture.library
        let albumID = try XCTUnwrap(library.recentlyAddedAlbums(limit: 12, includingExternalSongs: true).first?.id)
        let preferred = try XCTUnwrap(library.scopedPreferredArtworkSong(forAlbumID: albumID))
        var attempts = ArtworkFallbackAttempts()
        attempts.recordFailure(songID: preferred.id, reference: preferred.coverArtFileName, identity: preferred.id)
        var tried = 0
        while tried < 5 {
            let synchronous = library.scopedAlternateArtworkSong(
                forAlbumID: albumID, excludingSongIDs: attempts.songIDs, excludingReferences: attempts.references
            )
            let offTheMain = await TVAlbumArtworkSongs.alternate(forAlbumID: albumID, after: attempts, in: library)
            XCTAssertEqual(offTheMain?.id, synchronous?.id)
            guard let next = synchronous else { break }
            attempts.recordFailure(songID: next.id, reference: next.coverArtFileName, identity: next.id)
            tried += 1
        }
        XCTAssertEqual(tried, 2, "the other two songs with covers, then none")
        await library.stopCatalogMirror()
    }

    // MARK: 顶栏「有声」、播客页,首页「喜欢的专辑」,串烧键

    private func podcastEpisodes(_ count: Int) -> [Song] {
        (1...count).map { number in
            Song(
                id: "episode-\(number)", title: "Episode \(number)", albumTitle: "Show", artistName: "Host",
                duration: 900, fileFormat: .mp3, filePath: "/Podcasts/Show/\(number).mp3", sourceID: Self.sourceID,
                genre: "Podcast"
            )
        }
    }

    /// 曲库概况落到这一版目录上的那一份(读 `hasSpokenWordSongs` 排上主线程外的读,等它落地)。
    private func landedPresence(
        _ store: TVStore, where accept: (TVLibraryContentPresence.Answer) -> Bool = { _ in true }
    ) async throws -> TVLibraryContentPresence.Answer {
        let host = try XCTUnwrap(store.library.catalogHost)
        for _ in 0..<500 {
            _ = store.hasSpokenWordSongs
            if let answer = store.catalogLookups.contentPresence.answer,
               answer.token.songs == host.revisions.songs, accept(answer) {
                return answer
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("the library content presence never landed")
        throw CancellationError()
    }

    /// 顶栏「有声」页签、播客页要的两项在主线程外按目录修订读,与以前在主线程上问目录的一样。冷启动一份都没记过时当作
    /// 没有(不在主线程上问),读到了才有;读到的记下来,下次启动(同一个曲库)第一份读到之前就用它,换了曲库不用;
    /// 目录变了先给上一份,新的落地再换。
    func testLibraryContentPresenceReadsOffTheMainAndStartsFromTheRememberedAnswer() async throws {
        let music = musicSongs(4)
        let books = chapters(book: "Presence Book", count: 2)
        let fixture = try await makeFixture(songs: music + books + podcastEpisodes(2))
        defer { fixture.cleanup() }
        let store = fixture.store
        let catalog = try XCTUnwrap(store.caughtUpCatalog)
        func synchronous() throws -> TVLibraryContentPresence.Flags {
            TVLibraryContentPresence.Flags(
                hasSpokenWord: try catalog.containsSongs(LibrarySongScope(kinds: [.spokenWord])),
                hasLocalPodcasts: try catalog.containsSongs(LibrarySongScope(kinds: [.podcast]))
            )
        }
        XCTAssertEqual(try synchronous(), .init(hasSpokenWord: true, hasLocalPodcasts: true))
        XCTAssertNil(fixture.defaults.dictionary(forKey: TVLibraryContentPresence.defaultsKey))
        XCTAssertFalse(store.hasSpokenWordSongs, "cold start with nothing remembered: not read on the main thread")
        XCTAssertFalse(store.hasLocalPodcastSongs)
        let first = try await landedPresence(store)
        XCTAssertEqual(first.flags, try synchronous())
        XCTAssertTrue(store.hasSpokenWordSongs)
        XCTAssertTrue(store.hasLocalPodcastSongs)

        // 下次启动:同一个曲库、同一份设置,第一份读到之前就是上次那一份;换一个曲库不拿来用。
        let relaunch = TVLibraryContentPresence()
        XCTAssertEqual(relaunch.flags(library: fixture.library, defaults: fixture.defaults), first.flags)
        XCTAssertNil(relaunch.answer)
        let other = try await makeFixture(songs: musicSongs(2, prefix: "other"))
        defer { other.cleanup() }
        XCTAssertEqual(TVLibraryContentPresence().flags(library: other.library, defaults: fixture.defaults), .empty)
        XCTAssertEqual(
            TVLibraryContentPresence.libraryKey(
                storageDirectory: URL(fileURLWithPath: "/var/home/app/Library/Caches/Primuse", isDirectory: true),
                home: "/var/home/app"
            ),
            "Library/Caches/Primuse"
        )
        XCTAssertEqual(
            TVLibraryContentPresence.libraryKey(storageDirectory: URL(fileURLWithPath: "/elsewhere/Primuse"), home: "/var/home/app"),
            "/elsewhere/Primuse"
        )

        // 本机播客没了(按扫描的口径交这个源的整份歌):先给上一份,新的落地再换,记下的跟着换。
        fixture.library.addSongs(music + books, affectedSourceIDs: [Self.sourceID])
        await fixture.library.waitForPendingIndex()
        await fixture.library.waitForCatalogMirror()
        XCTAssertFalse(try synchronous().hasLocalPodcasts)
        XCTAssertTrue(store.hasLocalPodcastSongs, "the last answer until the new one lands")
        let second = try await landedPresence(store) { !$0.flags.hasLocalPodcasts }
        XCTAssertEqual(second.flags, try synchronous())
        XCTAssertTrue(store.hasSpokenWordSongs)
        XCTAssertFalse(store.hasLocalPodcastSongs)
        XCTAssertEqual(TVLibraryContentPresence().flags(library: fixture.library, defaults: fixture.defaults), second.flags)
        await other.library.stopCatalogMirror()
        await fixture.library.stopCatalogMirror()
    }

    /// 首页「喜欢的专辑」一排落到的那一份(最多等 5 秒)。
    private func landedLikedAlbums(
        _ store: TVStore, favorites: LibraryFavoritesStore, where accept: ([String]) -> Bool
    ) async throws -> [String] {
        for _ in 0..<500 {
            let ids = store.likedAlbums(forHome: favorites).map(\.id)
            if accept(ids) { return ids }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("the home liked albums never landed")
        throw CancellationError()
    }

    /// 首页「喜欢的专辑」一排:冷启动第一份没到之前没有专辑(不在主线程上同步读整库专辑),落地的与同步读的一样
    /// (最近喜欢的在前);喜欢又变了先给上一份,新的落地再换;放掉答案(退到后台)以后重读时这一排照旧在。
    func testHomeLikedAlbumsWaitForTheOffMainAnswerAndMatchTheSynchronousRead() async throws {
        let fixture = try await makeFixture(songs: albumSongs(8))
        defer { fixture.cleanup() }
        let library = fixture.library
        let store = fixture.store
        let favorites = LibraryFavoritesStore(fileURL: fixture.directory.appendingPathComponent("liked-albums.json"))
        let albums = library.catalogAlbums()
        XCTAssertEqual(albums.count, 8)
        for index in [2, 5, 0] { favorites.setLiked(true, album: albums[index]) }
        func synchronous() -> [String] {
            favorites.likedAlbums(in: library.catalogAlbums()).prefix(24).map(\.id)
        }
        XCTAssertEqual(synchronous(), [albums[0].id, albums[5].id, albums[2].id])

        XCTAssertTrue(store.likedAlbums(forHome: favorites).isEmpty, "cold start: the row waits for its off-main answer")
        XCTAssertNil(store.likedAlbumsCache, "nothing was read synchronously")
        let landed = try await landedLikedAlbums(store, favorites: favorites) { !$0.isEmpty }
        XCTAssertEqual(landed, synchronous())

        favorites.setLiked(true, album: albums[7])
        XCTAssertEqual(store.likedAlbums(forHome: favorites).map(\.id), landed, "the last answer until the new one lands")
        let fresh = try await landedLikedAlbums(store, favorites: favorites) { $0.count == 4 }
        XCTAssertEqual(fresh, synchronous())
        XCTAssertEqual(fresh.first, albums[7].id)

        store.catalogLookups.removeAll()
        XCTAssertEqual(store.likedAlbums(forHome: favorites).map(\.id), fresh, "released answers: the row stays while re-reading")
        await library.stopCatalogMirror()
    }

    /// 串烧键要的可见音乐首数:主线程外读好的那一份(读的时候排上首页概况的读,等它落地)。
    private func knownMusicSongCount(_ store: TVStore) async throws -> Int {
        for _ in 0..<500 {
            _ = store.homeLibrarySummary
            if let count = store.knownMusicSongCount { return count }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("the music song count never arrived off the main thread")
        throw CancellationError()
    }

    /// 首页串烧键要的可见音乐首数只用主线程外读好的(首页曲库概况、目录计数),与同步数的一样;按钮的答案照旧是那一条
    /// 规则(有一首能串的可见音乐才可用),没有音乐时不可用。
    func testMedleyButtonUsesTheOffMainMusicCountAndKeepsItsRule() async throws {
        let fixture = try await makeFixture(songs: musicSongs(8))
        defer { fixture.cleanup() }
        let store = fixture.store
        let catalog = try XCTUnwrap(store.caughtUpCatalog)
        let synchronousCount = try catalog.songCount(.visibleMusic)
        XCTAssertEqual(synchronousCount, 8)
        if let known = store.knownMusicSongCount { XCTAssertEqual(known, synchronousCount) }
        let summary = try await answeredSummary(store)
        XCTAssertEqual(summary.musicSongCount, synchronousCount)
        let known = try await knownMusicSongCount(store)
        XCTAssertEqual(known, synchronousCount)
        let eligible = await store.refreshLibraryMedleyEligibility()
        let synchronousRule = fixture.library.catalogScopedSongs(.visibleMusic).contains {
            !$0.isCueTrack && $0.mvPath == nil && !$0.isStandaloneMusicVideo
        }
        XCTAssertTrue(eligible)
        XCTAssertEqual(eligible, synchronousRule)
        XCTAssertTrue(store.canPlayLibraryMedley)
        await fixture.library.stopCatalogMirror()

        let spokenOnly = try await makeFixture(songs: chapters(book: "Medley Book", count: 3))
        defer { spokenOnly.cleanup() }
        let spokenStore = spokenOnly.store
        let noMusic = await spokenStore.refreshLibraryMedleyEligibility()
        XCTAssertFalse(noMusic)
        let noMusicCount = try await knownMusicSongCount(spokenStore)
        XCTAssertEqual(noMusicCount, 0)
        XCTAssertFalse(spokenStore.canPlayLibraryMedley)
        await spokenOnly.library.stopCatalogMirror()
    }

    /// 目录正忙时停用音乐源:页面先重读的那一遍,停用的源的歌还在。目录把它们藏起来之后还要再重读一遍,
    /// 不然首页区块和智能歌单卡片一直留着停用的源。
    func testPagesRereadAfterABusyCatalogHidesADisabledSource() async throws {
        let fixture = try await makeFixture(songs: musicSongs(4))
        defer { fixture.cleanup() }
        let library = fixture.library
        let store = fixture.store
        let second = MusicSource(id: "tv-offmain-second", name: "Second", type: .local)
        try store.sourcesStore.addDurably(second)
        library.addSongs((0..<3).map { index in
            Song(id: "second-\(index)", title: "Second \(index)", albumTitle: "Second", artistName: "Someone",
                 trackNumber: index + 1, duration: 200, fileFormat: .flac, filePath: "/Second/\(index).flac", sourceID: second.id)
        }, affectedSourceIDs: [second.id])
        let date = Date(timeIntervalSince1970: 1_790_000_000)
        library.applyRemoteSmartPlaylist(SmartPlaylist(id: "tv-offmain-smart", name: "Everything", createdAt: date, updatedAt: date))
        await library.waitForPendingIndex()
        await library.waitForCatalogMirror()
        store.refreshVisibility()
        try await waitForSmartPlaylistCount(7, in: store)

        // 目录的工作队列被占着。放行有上限:万一主线程上有人同步等它,用例失败而不是一直挂着。
        let mirror = try XCTUnwrap(library.catalogHost).mirror
        let release = DispatchSemaphore(value: 0)
        mirror.workQueue.async { _ = release.wait(timeout: .now() + .seconds(20)) }
        store.setSourceEnabled(second.id, false)
        XCTAssertTrue(mirror.stillShowsDisabledSources, "fixture: the catalog is still busy")
        XCTAssertEqual(store.smartPlaylists.first?.count, 7, "fixture: the page reread before the source was hidden")
        let revision = store.libraryContentRevision

        release.signal()
        try await waitForSmartPlaylistCount(4, in: store)
        XCTAssertGreaterThan(store.libraryContentRevision, revision, "home sections reread only when this moves")
        XCTAssertFalse(mirror.stillShowsDisabledSources)
        XCTAssertNil(store.catalogStillHidingSources)
        await library.stopCatalogMirror()
    }

    private func waitForSmartPlaylistCount(_ count: Int, in store: TVStore, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while store.smartPlaylists.first?.count != count, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(store.smartPlaylists.first?.count, count, line: line)
    }
}
#endif
