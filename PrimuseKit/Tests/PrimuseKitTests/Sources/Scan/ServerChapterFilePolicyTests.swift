import Foundation
import Testing
@testable import PrimuseKit

/// 服务器上改过书，不等于换了音频文件：下载凭据认的版本、日期、大小留着，名字、封面、先后照样跟上；真换了文件还认得出。
/// 行都由两种服务器的目录代码生成，和扫描时写进曲库的一样。
@Suite("A book edited on the server is not a replaced file")
struct ServerChapterFilePolicyTests {
    private static func changed(_ existing: Song, _ incoming: Song) -> Bool {
        ServerSongCatalogMergePolicy.contentChanged(existing: existing, incoming: incoming)
    }

    private static func merged(_ existing: Song, _ incoming: Song) -> Song {
        ServerSongCatalogMergePolicy.merged(existing: existing, incoming: incoming)
    }

    // MARK: - Audiobookshelf

    /// 服务器上的一本书。清单里的一行和展开后的条目都由它生成，签名照真的扫描从清单那一行算。
    private struct ShelfBook {
        struct File {
            var ino: String
            var size: Int
            var name: String
            var track: Int?
            var disc: Int?
        }

        var title = "纸塔"
        var author: String? = "刘试欣"
        var narrator: String? = "冯测松"
        var genre: String? = "悬疑"
        var year: Int? = 2008
        var hasCover = true
        var updatedAt = 1_700_000_000_000
        var libraryName = "有声书"
        var files = [
            File(ino: "11", size: 1_000, name: "CD1-01", track: 1, disc: 1),
            File(ino: "12", size: 2_000, name: "CD1-02", track: 2, disc: 1),
            File(ino: "21", size: 3_000, name: "CD2-01", track: 1, disc: 2),
        ]

        var library: AudiobookshelfLibrary {
            AudiobookshelfLibrary(id: "lib", name: libraryName, mediaType: .book)
        }

        func json(expanded: Bool) -> [String: Any] {
            var metadata: [String: Any] = ["title": title]
            if let author { metadata["authors"] = [["id": "au-1", "name": author]] }
            if let narrator { metadata["narrators"] = [narrator] }
            if let genre { metadata["genres"] = [genre] }
            if let year { metadata["publishedYear"] = String(year) }
            var media: [String: Any] = ["metadata": metadata, "numTracks": files.count]
            if hasCover { media["coverPath"] = "/metadata/items/li_1/cover.jpg" }
            if expanded {
                media["audioFiles"] = files.enumerated().map { index, file -> [String: Any] in
                    let info: [String: Any] = ["filename": "\(file.name).mp3", "ext": ".mp3", "size": file.size]
                    var row: [String: Any] = ["ino": file.ino, "index": index + 1, "duration": 600.0, "metadata": info]
                    if let track = file.track { row["trackNumFromMeta"] = track }
                    if let disc = file.disc { row["discNumFromMeta"] = disc }
                    return row
                }
            }
            return [
                "id": "li_1", "libraryId": "lib", "mediaType": "book",
                "addedAt": 1_690_000_000_000, "updatedAt": updatedAt, "media": media,
            ]
        }

        /// `signed` 为假：150 之前的版本写下的行，版本里还没有清单签名那一段。
        func rows(signed: Bool = true) throws -> [Song] {
            let item = try #require(AudiobookshelfCatalogItem(json: json(expanded: true)))
            guard signed else { return item.makeSongs(sourceID: "abs") }
            let listed = try #require(AudiobookshelfCatalogItem(json: json(expanded: false)))
            return item.catalogSongs(sourceID: "abs", libraryID: "lib", signature: listed.catalogSignature(in: library))
        }

        func bookEntries() throws -> [Song] {
            let listed = try #require(AudiobookshelfCatalogItem(json: json(expanded: false)))
            return listed.catalogBookEntries(
                sourceID: "abs",
                libraryID: "lib",
                signature: listed.catalogSignature(in: library)
            )
        }
    }

    @Test("Editing a book keeps every file, also for rows written by older versions", arguments: [true, false])
    func editedBook(signed: Bool) throws {
        let before = ShelfBook()
        var after = before
        after.title = "纸塔 (修订版)"
        after.author = "刘试欣, 夜航"
        after.narrator = "暮春"
        after.genre = "推理"
        after.year = 2021
        after.updatedAt += 86_400_000
        after.libraryName = "书房"
        let stored = try before.rows(signed: signed)
        let listed = try after.rows()
        #expect(stored.count == 3 && listed.count == 3)
        for (old, new) in zip(stored, listed) {
            var mine = old
            // 本机的东西：文字稿、播放时量准的时长。
            mine.lyricsText = "第一段"
            mine.duration = 655.25
            #expect(mine.revision != new.revision)
            #expect(mine.lastModified != new.lastModified)
            #expect(!Self.changed(mine, new))

            let row = Self.merged(mine, new)
            #expect(row.albumTitle == "纸塔 (修订版)")
            #expect(row.albumArtistName == "刘试欣, 夜航")
            #expect(row.artistName == "暮春")
            #expect(row.genre == "推理")
            #expect(row.year == 2021)
            #expect(row.coverArtFileName == new.coverArtFileName)
            #expect(row.coverArtFileName != old.coverArtFileName)
            // 下载和保持离线认的几样一个不动。
            #expect(row.revision == old.revision)
            #expect(row.lastModified == old.lastModified)
            #expect(row.fileSize == old.fileSize)
            #expect(row.filePath == old.filePath)
            #expect(row.fileFormat == old.fileFormat)
            #expect(row.lyricsText == "第一段")
            #expect(row.duration == 655.25)
            // 提交时还要再合并一次，下次扫描又合并一次，结果都不再变。
            #expect(Self.merged(mine, row) == row)
            #expect(Self.merged(row, new) == row)
        }
    }

    @Test("Renaming a library changes no row at all")
    func renamedLibrary() throws {
        let before = ShelfBook()
        var after = before
        after.libraryName = "书房"
        let stored = try before.rows()
        let listed = try after.rows()
        #expect(stored.map(\.revision) != listed.map(\.revision))
        #expect(ServerSongCatalogMergePolicy.mergedSnapshot(existing: stored, candidate: listed) == stored)
    }

    @Test("A file rewritten in place is still noticed, and only that one")
    func rewrittenFile() throws {
        let before = ShelfBook()
        var after = before
        after.updatedAt += 1_000
        after.files[1].size = 2_048
        let stored = try before.rows()
        let listed = try after.rows()
        #expect(zip(stored, listed).map { Self.changed($0, $1) } == [false, true, false])
        let row = Self.merged(stored[1], listed[1])
        #expect(row.fileSize == 2_048)
        #expect(row.revision == listed[1].revision)
        #expect(row.lastModified == listed[1].lastModified)
    }

    @Test("Files renamed and reordered on the server play in the new order")
    func reorderedFiles() throws {
        let before = ShelfBook()
        var after = before
        after.updatedAt += 1_000
        // 文件号和大小没变，换了文件名和先后，碟号没有了。
        after.files = [
            .init(ino: "21", size: 3_000, name: "01", track: 1, disc: nil),
            .init(ino: "11", size: 1_000, name: "02", track: 2, disc: nil),
            .init(ino: "12", size: 2_000, name: "03", track: 3, disc: nil),
        ]
        let stored = Dictionary(uniqueKeysWithValues: try before.rows().map { ($0.id, $0) })
        let listed = try after.rows()
        let rows = try listed.map { song -> Song in
            let mine = try #require(stored[song.id])
            #expect(!Self.changed(mine, song))
            return Self.merged(mine, song)
        }
        #expect(rows.map(\.title) == ["01", "02", "03"])
        #expect(rows.allSatisfy { $0.discNumber == nil })
        // 留着旧碟号的话，「CD2-01」会排到最后。
        #expect(AlbumTrackOrder.sorted(Array(rows.reversed())).map(\.id) == listed.map(\.id))
        #expect(rows.map(\.revision) == listed.map { stored[$0.id]?.revision })
    }

    @Test("A cover and people taken off a book on the server go, what the device or the listener added stays")
    func clearedFields() throws {
        let before = ShelfBook()
        var after = before
        after.updatedAt += 1_000
        after.author = nil
        after.genre = nil
        after.year = nil
        after.hasCover = false
        var mine = try before.rows()[0]
        let listed = try after.rows()[0]
        #expect(listed.coverArtFileName == nil)
        let row = Self.merged(mine, listed)
        #expect(row.albumArtistName == nil)
        #expect(row.artistName == "冯测松")
        #expect(row.coverArtFileName == nil)
        // 流派、年份空着时分不出是服务器清掉的，还是它本来就没有、本机补上的：和别的服务器一样留着。
        #expect(row.genre == "悬疑")
        #expect(row.year == 2008)
        // 提交时还要对着库里那一行再合并一次，清掉的不会又回来。
        #expect(Self.merged(mine, row) == row)

        // 封面没动，只清了作者和演播者：封面引用里的修改时间走了，照样看得出书改过。
        after.hasCover = true
        after.narrator = nil
        let anonymous = Self.merged(mine, try after.rows()[0])
        #expect(anonymous.artistName == nil)
        #expect(anonymous.albumArtistName == nil)

        // 本机刮到的封面不是服务器的，不跟着撤。
        let scraped = "scraped-" + String(repeating: "a", count: 64) + ".jpg"
        mine.coverArtFileName = scraped
        #expect(Self.merged(mine, listed).coverArtFileName == scraped)

        // 用户改过的一章只换封面，字都是他的，清空的碟号也不会填回来。
        mine = try before.rows()[0]
        mine.title = "我起的名字"
        mine.discNumber = nil
        mine.userMetadataEditedAt = Date(timeIntervalSince1970: 1_700_000_500)
        after = before
        after.title = "纸塔 (修订版)"
        after.updatedAt += 1_000
        let renamed = try after.rows()[0]
        let edited = Self.merged(mine, renamed)
        #expect(edited.title == "我起的名字")
        #expect(edited.albumTitle == "纸塔")
        #expect(edited.discNumber == nil)
        #expect(edited.coverArtFileName == renamed.coverArtFileName)
        #expect(edited.revision == mine.revision)
    }

    /// 选中几章「补全缺失信息」：服务器空着的歌手、流派、年份从网上补上，行上不打「用户改过」的记号。
    private static func filledInHere(_ song: Song) -> Song {
        var row = song
        row.artistName = "夜航"
        row.albumArtistName = "夜航"
        row.genre = "推理"
        row.year = 2019
        return row
    }

    @Test("What the listener had filled in stays while nobody edits the book", arguments: [true, false])
    func filledInFields(hasCover: Bool) throws {
        var book = ShelfBook()
        book.author = nil
        book.narrator = nil
        book.genre = nil
        book.year = nil
        book.hasCover = hasCover
        let listed = try book.rows()
        for song in listed {
            let mine = Self.filledInHere(song)
            #expect(Self.merged(mine, song) == mine)
            #expect(TVScanPipelinePolicy.reconciledSkeleton(existing: mine, candidate: song) == mine)
        }
        // 手机上的行一直留着最早的版本，书改过一次就再也对不上：那以后补上的，刷新时照样留着。
        var renamed = book
        renamed.title = "纸塔 (修订版)"
        renamed.updatedAt += 86_400_000
        for (old, new) in zip(listed, try renamed.rows()) {
            let mine = Self.filledInHere(Self.merged(old, new))
            #expect(mine.revision != new.revision)
            #expect(Self.merged(mine, new) == mine)
        }
    }

    private static func episode(
        title: String = "第一集", number: Int = 7, season: Int? = 2, size: Int = 5_000, updatedAt: Int = 1_700_000_000_000,
        hasCover: Bool = false
    ) throws -> Song {
        let info: [String: Any] = ["filename": "ep.mp3", "ext": ".mp3", "size": size]
        let audio: [String: Any] = ["ino": "90", "duration": 1_800.0, "metadata": info]
        var row: [String: Any] = [
            "id": "ep-1", "index": 1, "title": title, "episode": number,
            "publishedAt": 1_699_000_000_000, "audioFile": audio,
        ]
        if let season { row["season"] = season }
        var media: [String: Any] = ["metadata": ["title": "夜航记"], "numEpisodes": 1, "episodes": [row]]
        if hasCover { media["coverPath"] = "/metadata/items/li_show/cover.jpg" }
        let item = try #require(AudiobookshelfCatalogItem(json: [
            "id": "li_show", "libraryId": "lib", "mediaType": "podcast",
            "addedAt": 1_690_000_000_000, "updatedAt": updatedAt, "media": media,
        ]))
        return try #require(item.catalogSongs(sourceID: "abs", libraryID: "lib", signature: "abs2-\(updatedAt)").first)
    }

    @Test("Checking a show for new episodes leaves the old ones alone; a re-uploaded one is new")
    func podcastEpisodes() throws {
        let stored = try Self.episode()
        // 每查一次更新，整个节目的修改时间都往前走。
        #expect(Self.merged(stored, try Self.episode(updatedAt: 1_700_003_600_000)) == stored)
        let renumbered = try Self.episode(title: "预告", number: 0, season: nil, updatedAt: 1_700_007_200_000)
        #expect(!Self.changed(stored, renumbered))
        let row = Self.merged(stored, renumbered)
        #expect(row.title == "预告")
        #expect(row.trackNumber == 0)
        #expect(row.discNumber == nil)
        #expect(Self.changed(stored, try Self.episode(size: 5_120)))

        // 查更新推着封面引用里的时间走，不等于节目改过：服务器没给作者的，本机补上的留着。
        var mine = try Self.episode(hasCover: true)
        mine.artistName = "夜航"
        mine.albumArtistName = "夜航"
        mine.genre = "历史"
        let checked = try Self.episode(updatedAt: 1_700_003_600_000, hasCover: true)
        #expect(checked.coverArtFileName != mine.coverArtFileName)
        var kept = mine
        kept.coverArtFileName = checked.coverArtFileName
        #expect(Self.merged(mine, checked) == kept)
    }

    // MARK: - Ting Reader

    private static func chapter(
        path: String = "/books/纸塔/01.mp3", duration: TimeInterval = 1_800, title: String = "第一章",
        book: String = "book-1", bookTitle: String = "纸塔", cover: String? = "/books/纸塔/cover.jpg",
        author: String? = "刘试欣", narrator: String? = "冯测松"
    ) -> Song {
        let chapters = [
            TingReaderChapter(id: "c1", bookID: book, title: title, path: path, duration: duration),
            TingReaderChapter(id: "c2", bookID: book, title: "第二章", path: "/books/纸塔/02.mp3", duration: 900),
        ]
        let listed = TingReaderBook(
            id: book, libraryID: "lib", title: bookTitle, author: author, narrator: narrator,
            coverPath: cover, createdAt: Date(timeIntervalSince1970: 1_690_000_000)
        )
        return TingReaderCatalogBook(book: listed, chapters: chapters).makeSongs(sourceID: "ting")[0]
    }

    @Test("A chapter moved on the server's disk is the same file")
    func movedChapter() {
        let stored = Self.chapter()
        let moved = Self.chapter(
            path: "/books/第一部/纸塔/01.mp3", title: "第一章 启航", bookTitle: "纸塔 (全本)", cover: "/books/第一部/纸塔/cover.jpg"
        )
        #expect(moved.revision != stored.revision)
        #expect(!Self.changed(stored, moved))
        let row = Self.merged(stored, moved)
        #expect(row.title == "第一章 启航")
        #expect(row.albumTitle == "纸塔 (全本)")
        #expect(row.coverArtFileName == moved.coverArtFileName)
        #expect(row.serverFilePath == "/books/第一部/纸塔/01.mp3")
        #expect(row.revision == stored.revision)
        #expect(row.filePath == stored.filePath)
        // 中文章名里带引号、破折号的也照样跟上。
        #expect(Self.merged(stored, Self.chapter(title: "第二章 “启航”——下")).title == "第二章 “启航”——下")
        #expect(Self.merged(stored, Self.chapter(cover: nil)).coverArtFileName == nil)
    }

    @Test("Ting Reader has no date to compare: only a renamed book takes away what was filled in for its people")
    func filledInChapter() {
        let listed = Self.chapter(author: nil, narrator: nil)
        let mine = Self.filledInHere(listed)
        #expect(Self.merged(mine, listed) == mine)
        #expect(TVScanPipelinePolicy.reconciledSkeleton(existing: mine, candidate: listed) == mine)
        let moved = Self.merged(mine, Self.chapter(
            path: "/books/第一部/纸塔/01.mp3", cover: "/books/第一部/纸塔/cover.jpg", author: nil, narrator: nil
        ))
        #expect(moved.artistName == "夜航")
        #expect(moved.albumArtistName == "夜航")

        let renamed = Self.merged(mine, Self.chapter(bookTitle: "纸塔 (全本)", author: nil, narrator: nil))
        #expect(renamed.artistName == nil)
        #expect(renamed.albumArtistName == nil)
        #expect(renamed.genre == "推理")
        #expect(renamed.year == 2019)
        // 服务器后来登记了演播者，以它为准。
        #expect(Self.merged(mine, Self.chapter(author: nil)).artistName == "冯测松")
    }

    @Test("A length the server learns later is not a new file, a different length afterwards is")
    func lengthLearnedLater() {
        let unknown = Self.chapter(duration: 0)
        let known = Self.chapter(duration: 1_800)
        #expect(!Self.changed(unknown, known))
        let row = Self.merged(unknown, known)
        #expect(row.duration == 1_800)
        #expect(row.revision == unknown.revision)
        // 版本还是「不知道时长」时的那一个，之后真换了音频照样认得出。
        #expect(!Self.changed(row, Self.chapter(duration: 1_801)))
        #expect(Self.changed(row, Self.chapter(duration: 1_860)))

        // 服务器这次没探测出来，报回 0：什么都不动。
        #expect(!Self.changed(known, unknown))
        #expect(Self.merged(known, unknown) == known)
        #expect(!Self.changed(known, Self.chapter(duration: 1_802)))
        #expect(Self.changed(known, Self.chapter(duration: 1_803)))
    }

    @Test("The length measured while playing is not compared with the server's")
    func lengthMeasuredHere() {
        // 服务器估的 1800 秒，播放时量出来是 1920 秒，写回了库里。
        var stored = Self.chapter()
        stored.duration = 1_920.37
        #expect(!Self.changed(stored, Self.chapter()))
        #expect(Self.merged(stored, Self.chapter()) == stored)
        #expect(Self.changed(stored, Self.chapter(duration: 2_400)))

        // 服务器还不知道时长时先在本机放过：它头一次报的和量的对不上，不算换了文件；往后按它报的比。
        var played = Self.chapter(duration: 0)
        played.duration = 1_920.37
        let first = Self.chapter(duration: 1_800)
        #expect(!Self.changed(played, first))
        let row = Self.merged(played, first)
        #expect(row.duration == 1_800)
        #expect(!Self.changed(row, first))
        #expect(Self.changed(row, Self.chapter(duration: 2_400)))
    }

    @Test("An address that changes keeps the file unless it names another audio format")
    func changedAddress() {
        let stored = Self.chapter(path: "https://cdn.example.com/ep1.mp3?sign=a")
        #expect(!Self.changed(stored, Self.chapter(path: "https://cdn.example.com/ep1.mp3?sign=b")))
        #expect(!Self.changed(stored, Self.chapter(path: "https://cdn.example.com/listen/1")))
        #expect(Self.changed(stored, Self.chapter(path: "https://cdn.example.com/ep1.m4a?sign=b")))
        // m4b 和 m4a 是同一种容器，改个后缀不算。
        #expect(!Self.changed(Self.chapter(path: "/books/1.m4a"), Self.chapter(path: "/books/1.m4b")))
        // 原来认不出格式、当成 mp3 的，知道了就改过来，不然会用错解码器。
        let named = Self.merged(Self.chapter(path: "/books/1"), Self.chapter(path: "/books/1.m4a"))
        #expect(named.fileFormat == .m4a)
    }

    @Test("A chapter merged into another book takes its download along")
    func mergedBook() {
        let stored = Self.chapter()
        let row = Self.merged(stored, Self.chapter(path: "/books/全集/01.mp3", book: "book-2", bookTitle: "纸塔全集"))
        #expect(row.id == stored.id)
        #expect(row.filePath == "/tingreader/books/book-2/chapters/c1.mp3")
        #expect(SourceStableCacheTransitionPolicy.decision(
            previousPath: stored.filePath, currentPath: row.filePath,
            previousRevision: stored.revision, currentRevision: row.revision,
            previousSize: stored.fileSize, currentSize: row.fileSize
        ) == .migrate)
    }

    // MARK: - Apple TV

    @Test("Apple TV takes over names, covers and order, and the version with them")
    func televisionRows() throws {
        let before = ShelfBook()
        var after = before
        after.title = "纸塔 (修订版)"
        after.updatedAt += 86_400_000
        after.files[0].name = "序章"
        for (old, new) in zip(try before.rows(), try after.rows()) {
            // 快照带来的行还是 64 位的长 id，电视自己扫出来的是前 32 位。
            var mine = old
            mine.lyricsText = "第一段"
            mine.dateAdded = Date(timeIntervalSince1970: 1_000)
            var candidate = new
            candidate.id = TVScanPipelinePolicy.canonicalSongID(new.id)
            let row = TVScanPipelinePolicy.reconciledSkeleton(existing: mine, candidate: candidate)
            #expect(row.id == candidate.id)
            #expect(row.title == new.title)
            #expect(row.albumTitle == "纸塔 (修订版)")
            #expect(row.coverArtFileName == new.coverArtFileName)
            #expect(row.revision == new.revision)
            #expect(row.lastModified == new.lastModified)
            #expect(row.lyricsText == "第一段")
            #expect(row.dateAdded == mine.dateAdded)
            #expect(TVScanPipelinePolicy.reconciledSkeleton(existing: row, candidate: candidate) == row)
        }

        after.files[0].size = 1_024
        var stored = try before.rows()[0]
        stored.lyricsText = "第一段"
        let replaced = TVScanPipelinePolicy.reconciledSkeleton(existing: stored, candidate: try after.rows()[0])
        #expect(replaced.fileSize == 1_024)
        #expect(replaced.lyricsText == nil)
    }

    @Test("Once taken over, the TV's next check finds nothing changed")
    func televisionIncrement() async throws {
        let before = ShelfBook()
        var after = before
        after.title = "纸塔 (修订版)"
        after.updatedAt += 86_400_000
        let listing = try JSONSerialization.data(
            withJSONObject: ["results": [after.json(expanded: false)], "total": 1] as [String: Any]
        )
        let details = try JSONSerialization.data(
            withJSONObject: ["libraryItems": [after.json(expanded: true)]] as [String: Any]
        )
        let client = AudiobookshelfServiceClient(
            sourceID: "abs", host: "books.invalid", port: nil, useSSL: true, basePath: nil,
            username: "", secret: "fixture", authType: .apiKey,
            transport: AudiobookshelfRequestTransport(data: { request in
                let url = try #require(request.url)
                let body = url.path == "/api/items/batch/get" ? details : listing
                return (body, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }, download: { _ in throw URLError(.unsupportedURL) })
        )
        let library = after.library
        func affected(_ rows: [Song]) async throws -> Set<String> {
            let delta = try await client.catalogDelta(libraries: [library], localCount: rows.count) { index in
                (rows[index].filePath, rows[index].revision)
            }
            return delta.affectedItems
        }
        let legacyStored = try before.rows()
        let first = try await affected(legacyStored)
        #expect(first == ["li_1"])

        let beforeBooks = try before.bookEntries()
        #expect(try await affected(beforeBooks) == ["li_1"])
        let taken = zip(beforeBooks, try after.bookEntries()).map {
            TVScanPipelinePolicy.reconciledSkeleton(existing: $0, candidate: $1)
        }
        let second = try await affected(taken)
        #expect(second.isEmpty)

        let mobileMerged = zip(beforeBooks, try after.bookEntries()).map {
            ServerSongCatalogMergePolicy.merged(existing: $0, incoming: $1)
        }
        #expect(try await affected(mobileMerged).isEmpty)
    }

    @Test("A Ting Reader book renamed without any other change reaches the TV")
    func televisionRename() {
        let stored = Self.chapter()
        let renamed = Self.chapter(title: "第一章 启航", bookTitle: "纸塔 (全本)", cover: "/books/纸塔/new.jpg")
        #expect(renamed.revision == stored.revision)
        let row = TVScanPipelinePolicy.reconciledSkeleton(existing: stored, candidate: renamed)
        #expect(row.title == "第一章 启航")
        #expect(row.albumTitle == "纸塔 (全本)")
        #expect(row.coverArtFileName == renamed.coverArtFileName)
    }

    // MARK: - 别的来源

    @Test("Other sources keep the general rule")
    func otherSources() {
        var stored = Song(
            id: "song", title: "Song", artistName: "Artist", discNumber: 2, fileFormat: .flac, filePath: "/songs/1.flac",
            sourceID: "music", fileSize: 1_024, genre: "Folk", revision: "r1"
        )
        stored.albumArtistName = "Band"
        #expect(!ServerChapterFilePolicy.applies(to: stored))
        var listed = stored
        listed.revision = "r2"
        #expect(ServerChapterFilePolicy.isReplaced(existing: stored, incoming: listed) == nil)
        #expect(Self.changed(stored, listed))
        // 曲库服务器空着的字段照旧留本机补的。
        listed.revision = "r1"
        listed.discNumber = nil
        listed.albumArtistName = nil
        listed.genre = nil
        #expect(Self.merged(stored, listed) == stored)
    }

    @Test("A folder that happens to be named like a server holds ordinary files", arguments: [
        "/tingreader/books/A/01.mp3", "/tingreader/books/A/chapters/01.mp3", "/audiobookshelf/items/A/files/01.mp3",
    ])
    func lookalikeFolder(path: String) {
        func file(_ title: String, album: String, artist: String, duration: TimeInterval = 0, _ revision: String) -> Song {
            Song(
                id: "file", title: title, albumTitle: album, artistName: artist, albumArtistName: artist, duration: duration,
                fileFormat: .mp3, filePath: path, sourceID: "dav", fileSize: 1_000,
                lastModified: Date(timeIntervalSince1970: 1_700_000_000), revision: revision
            )
        }
        var stored = file("启航", album: "纸塔", artist: "夜航", duration: 200, "etag-1")
        stored.genre = "民谣"
        stored.year = 2012
        // 电视重扫时先给的是还没读标签的一行：标题是文件名，专辑、歌手是文件夹名。
        let listed = file("01", album: "A", artist: "books", "etag-1")
        #expect(!ServerChapterFilePolicy.applies(to: listed))
        #expect(ServerChapterFilePolicy.isReplaced(existing: stored, incoming: listed) == nil)
        #expect(TVScanPipelinePolicy.reconciledSkeleton(existing: stored, candidate: listed) == stored)
        #expect(TVScanPipelinePolicy.canReuseMetadata(existing: stored, candidate: listed))
        // 大小没变、换过内容的照一般规矩认得出来。
        #expect(Self.changed(stored, file("01", album: "A", artist: "books", "etag-2")))
    }
}
