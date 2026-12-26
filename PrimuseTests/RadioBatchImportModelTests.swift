import PrimuseKit
import XCTest
@testable import Primuse

/// 批量添加电台:选中的文件可能是歌单或播客清单,要带着内容转到各自的页面。
@MainActor
final class RadioBatchImportModelTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("radio-import-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    /// 播客那一页读得懂的是清单内容;给它本机文件的路径,它只会说「这不是播客」。
    func testAPickedPodcastListArrivesWithItsContent() async throws {
        let file = try write("""
        <?xml version="1.0" encoding="UTF-8"?>
        <opml version="2.0"><body>
        <outline text="Harbour Lights" type="rss" xmlUrl="https://feeds.example.com/harbour.xml"/>
        </body></opml>
        """, to: "shows.opml")
        let model = RadioBatchImportModel()

        await model.loadFile(at: file, existing: [])

        XCTAssertTrue(model.showsPodcastImport)
        XCTAssertNil(model.errorMessage)
        let entries = try PodcastOPML.parse(Data(model.routedText.utf8))
        XCTAssertEqual(entries.map(\.feedURL.absoluteString), ["https://feeds.example.com/harbour.xml"])
    }

    /// 一份列着本地歌曲的 m3u 是歌单,不是一堆打不开的电台。
    func testAPickedSongListGoesToThePlaylistPage() async throws {
        let file = try write("""
        #EXTM3U
        #EXTINF:215,Nora Sample - Paper Boats
        Music/Nora Sample/Paper Boats.flac
        #EXTINF:187,Nora Sample - Harbour Lights
        Music/Nora Sample/Harbour Lights.flac
        """, to: "evening.m3u")
        let model = RadioBatchImportModel()

        await model.loadFile(at: file, existing: [])

        XCTAssertTrue(model.showsPlaylistImport)
        XCTAssertTrue(model.routedText.contains("Paper Boats.flac"))
        XCTAssertTrue(model.candidates.isEmpty)
        XCTAssertNil(model.errorMessage)
    }

    func testAPickedStationListIsShown() async throws {
        let file = try write("""
        #EXTM3U
        #EXTINF:-1,Harbour Radio
        https://stream.example.com/harbour.mp3
        """, to: "stations.m3u")
        let model = RadioBatchImportModel()

        await model.loadFile(at: file, existing: [])

        XCTAssertEqual(model.candidates.map(\.name), ["Harbour Radio"])
        XCTAssertFalse(model.showsPlaylistImport || model.showsPodcastImport)
    }

    /// 文件还在读就换了入口:读完的结果不能落到新入口里。
    func testAFileStillBeingReadDoesNotLandInAnotherEntry() async throws {
        let file = try write("https://stream.example.com/harbour.mp3", to: "stations.txt")
        let model = RadioBatchImportModel()
        model.selectEntry(.file)
        model.startLoadingFile(at: file, existing: [])
        let reading = model.fileLoadTask

        model.selectEntry(.paste)
        await reading?.value

        XCTAssertEqual(model.entry, .paste)
        XCTAssertTrue(model.candidates.isEmpty)
        XCTAssertNil(model.errorMessage)
    }

    private func write(_ text: String, to name: String) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        return url
    }
}
