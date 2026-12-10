import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 播放器从目录问来的归书按那一首所在源的令牌作废:别的源一批批入库时照旧有效(迷你条、播放页不再每批在主线程上
/// 重问),那个源动过、不知道源的变化、整库失效时作废。
@MainActor
final class SpokenWordCatalogBooksTests: XCTestCase {
    private static func change(
        sources: Set<String>?, everything: Bool = false, deleted: ContiguousArray<Int32> = []
    ) -> LibraryCatalogChange {
        LibraryCatalogChange(
            insertedRowids: [], updatedRowids: [1, 2], deletedRowids: deleted, touchedSourceIDs: sources,
            invalidatesEverything: everything, catalogRevision: 0
        )
    }

    func testPlacementsSurviveWritesToOtherSourcesOnly() {
        let revisions = LibraryCatalogRevisions()
        var books = SpokenWordCatalogBooks()
        let placement = SpokenWordCatalogBooks.Placement(bookID: "book-1", kind: .spokenWord)
        books.remember(placement, forSongID: "chapter", sourceToken: revisions.token(forSourceID: "abs"))
        books.remember(nil, forSongID: "song", sourceToken: revisions.token(forSourceID: "abs"))

        // 别的源扫描入库:一批一批提交,令牌不变,答案照旧(没有归书的那条也照旧)。
        for _ in 0..<5 { revisions.apply(Self.change(sources: ["navidrome"])) }
        XCTAssertEqual(books.placement(forSongID: "chapter", sourceToken: revisions.token(forSourceID: "abs")), placement)
        XCTAssertEqual(books.placement(forSongID: "song", sourceToken: revisions.token(forSourceID: "abs")), .some(nil))
        XCTAssertNil(books.placement(forSongID: "never-asked", sourceToken: revisions.token(forSourceID: "abs")))

        // 那个源自己动了:作废。
        revisions.apply(Self.change(sources: ["abs"]))
        XCTAssertNil(books.placement(forSongID: "chapter", sourceToken: revisions.token(forSourceID: "abs")))

        // 不知道源的变化(删除)、整库失效:作废。
        books.remember(placement, forSongID: "chapter", sourceToken: revisions.token(forSourceID: "abs"))
        revisions.apply(Self.change(sources: nil, deleted: [3]))
        XCTAssertNil(books.placement(forSongID: "chapter", sourceToken: revisions.token(forSourceID: "abs")))
        books.remember(placement, forSongID: "chapter", sourceToken: revisions.token(forSourceID: "abs"))
        revisions.apply(Self.change(sources: nil, everything: true))
        XCTAssertNil(books.placement(forSongID: "chapter", sourceToken: revisions.token(forSourceID: "abs")))
    }

    func testRememberedPlacementsStayBounded() {
        var books = SpokenWordCatalogBooks()
        let placement = SpokenWordCatalogBooks.Placement(bookID: "book", kind: .spokenWord)
        for index in 0..<(SpokenWordCatalogBooks.placementLimit + 10) {
            books.remember(placement, forSongID: "s\(index)", sourceToken: 1)
        }
        XCTAssertLessThanOrEqual(books.placements.count, SpokenWordCatalogBooks.placementLimit)
        // 再记一次已经记着的那一首不腾空。
        let before = books.placements.count
        books.remember(nil, forSongID: "s\(SpokenWordCatalogBooks.placementLimit + 9)", sourceToken: 2)
        XCTAssertEqual(books.placements.count, before)
    }

    func testSidecarIntroFallsBackFromEmptyDescTxtToMetadataAbsAndDiscParentFolder() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("book-intro-\(UUID().uuidString)", isDirectory: true)
        let discFolder = root.appendingPathComponent("CD1", isDirectory: true)
        try fm.createDirectory(at: discFolder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let chapterURL = discFolder.appendingPathComponent("01.m4a")
        try Data().write(to: chapterURL)
        // 空的 desc.txt 不应挡住后面的 Metadata.ABS。
        try Data("  \r\n".utf8).write(to: root.appendingPathComponent("desc.txt"))
        let abs = """
        ;ABMETADATA2
        title=24个比利·比利战争

        [DESCRIPTION]
        来自 metadata.abs 的有声书简介。

        [CHAPTER]
        start=0
        end=211.544
        title=01-发刊词
        """
        try Data(abs.utf8).write(to: root.appendingPathComponent("Metadata.ABS"))

        XCTAssertEqual(SpokenWordBookIntroLoader.sidecarIntro(nextTo: chapterURL), "来自 metadata.abs 的有声书简介。")
    }

    func testAudiobookshelfBookIntroReadsServerDescriptionAndLibraryFileSidecarFallback() async throws {
        let absBody = ";ABMETADATA2\n[DESCRIPTION]\n来自服务端旁路 metadata.abs 的简介。\n[CHAPTER]\nstart=0\n"
        let transport = AudiobookshelfRequestTransport(
            data: { request in
                let url = try XCTUnwrap(request.url)
                let response = { (body: Data) in
                    (body, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
                }
                switch url.path {
                case "/api/libraries":
                    return response(Data(#"{"libraries":[]}"#.utf8))
                case "/api/items/book_meta":
                    return response(Data(#"""
                    {"id":"book_meta","libraryId":"lib","mediaType":"book",
                     "media":{"metadata":{"title":"书A","description":"<p>服务端元数据简介</p>"},
                              "audioFiles":[{"ino":"11","index":1,"duration":60,"metadata":{"filename":"01.m4a","ext":".m4a","size":100}}]},
                     "libraryFiles":[]}
                    """#.utf8))
                case "/api/items/book_sidecar":
                    return response(Data(#"""
                    {"id":"book_sidecar","libraryId":"lib","mediaType":"book",
                     "media":{"metadata":{"title":"书B"},
                              "audioFiles":[{"ino":"21","index":1,"duration":60,"metadata":{"filename":"01.m4a","ext":".m4a","size":100}}]},
                     "libraryFiles":[{"ino":"99","metadata":{"filename":"metadata.abs","relPath":"metadata.abs","size":96}}]}
                    """#.utf8))
                case "/api/items/book_sidecar/file/99":
                    return response(Data(absBody.utf8))
                default:
                    return (Data(), HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!)
                }
            },
            download: { _ in throw URLError(.unsupportedURL) }
        )
        let source = AudiobookshelfSource(
            sourceID: "abs-test",
            host: "abs.invalid",
            port: nil,
            useSSL: true,
            basePath: nil,
            username: "",
            secret: "token",
            authType: .apiKey,
            transport: transport
        )

        let metaIntro = try await source.bookIntro(for: "/audiobookshelf/items/book_meta/files/11.m4a")
        XCTAssertEqual(metaIntro, "服务端元数据简介")

        let sidecarIntro = try await source.bookIntro(for: "/audiobookshelf/items/book_sidecar/files/21.m4a")
        XCTAssertEqual(sidecarIntro, "来自服务端旁路 metadata.abs 的简介。")
    }

    func testSidecarMetadataMergesDescTxtWithMetadataAbsAndReaderTxt() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("book-meta-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: folder) }

        let chapterURL = folder.appendingPathComponent("01-发刊词.m4a")
        try Data().write(to: chapterURL)
        try Data("《24个比利》来自 desc.txt 的导读正文。".utf8).write(to: folder.appendingPathComponent("desc.txt"))
        try Data("白夜剧场\r\n".utf8).write(to: folder.appendingPathComponent("reader.txt"))
        let abs = """
        ;ABMETADATA2
        title=【白夜剧场】24个比利·比利战争
        subtitle=狂销千万册纪实经典，多重人格分裂的另类体验
        authors=丹尼尔·凯斯
        publishedYear=2022
        genres=Audiobook, 灵异悬疑
        tags=人格分裂, 影视原著, 新品限免

        [DESCRIPTION]
        来自 metadata.abs 的备份简介。

        [CHAPTER]
        start=0
        """
        try Data(abs.utf8).write(to: folder.appendingPathComponent("metadata.abs"))

        let merged = try XCTUnwrap(SpokenWordBookIntroLoader.sidecarMetadata(nextTo: chapterURL))
        XCTAssertEqual(merged.intro, "《24个比利》来自 desc.txt 的导读正文。")
        XCTAssertEqual(merged.subtitle, "狂销千万册纪实经典，多重人格分裂的另类体验")
        XCTAssertEqual(merged.authors, ["丹尼尔·凯斯"])
        XCTAssertEqual(merged.narrators, ["白夜剧场"])
        XCTAssertEqual(merged.publishedYear, 2022)
        XCTAssertEqual(merged.genres, ["Audiobook", "灵异悬疑"])
        XCTAssertEqual(merged.tags, ["人格分裂", "影视原著", "新品限免"])
    }

    func testAudiobookshelfBookMetadataCombinesServerFieldsWithSidecarFallback() async throws {
        let absBody = [
            ";ABMETADATA2",
            "subtitle=旁路副标题",
            "tags=人格分裂, 悬疑",
            "[DESCRIPTION]",
            "旁路简介",
            "[CHAPTER]",
            "start=0",
        ].joined(separator: "\n")
        let transport = AudiobookshelfRequestTransport(
            data: { request in
                let url = try XCTUnwrap(request.url)
                let response = { (body: Data) in
                    (body, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
                }
                switch url.path {
                case "/api/libraries":
                    return response(Data(#"{"libraries":[]}"#.utf8))
                case "/api/items/billy":
                    return response(Data(#"""
                    {"id":"billy","libraryId":"lib","mediaType":"book",
                     "media":{"metadata":{"title":"【白夜剧场】24个比利·比利战争",
                                          "authors":[{"id":"a1","name":"丹尼尔·凯斯"}],
                                          "narrators":["白夜剧场"],
                                          "publishedYear":"2022",
                                          "genres":["Audiobook","灵异悬疑"]},
                              "audioFiles":[{"ino":"11","index":1,"duration":60,"metadata":{"filename":"01.m4a","ext":".m4a","size":100}}]},
                     "libraryFiles":[{"ino":"88","metadata":{"filename":"metadata.abs","relPath":"metadata.abs","size":120}}]}
                    """#.utf8))
                case "/api/items/billy/file/88":
                    return response(Data(absBody.utf8))
                default:
                    return (Data(), HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!)
                }
            },
            download: { _ in throw URLError(.unsupportedURL) }
        )
        let source = AudiobookshelfSource(
            sourceID: "abs-meta",
            host: "abs.invalid",
            port: nil,
            useSSL: true,
            basePath: nil,
            username: "",
            secret: "token",
            authType: .apiKey,
            transport: transport
        )

        let meta = try await source.bookMetadata(for: "/audiobookshelf/items/billy/files/11.m4a")
        let resolved = try XCTUnwrap(meta)
        XCTAssertEqual(resolved.authors, ["丹尼尔·凯斯"])
        XCTAssertEqual(resolved.narrators, ["白夜剧场"])
        XCTAssertEqual(resolved.publishedYear, 2022)
        XCTAssertEqual(resolved.genres, ["Audiobook", "灵异悬疑"])
        XCTAssertEqual(resolved.subtitle, "旁路副标题")
        XCTAssertEqual(resolved.tags, ["人格分裂", "悬疑"])
        XCTAssertEqual(resolved.intro, "旁路简介")
    }
}
