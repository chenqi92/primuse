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

    func testLargeFileOverOneThousandEntriesLoadsAndSelectsLastItem() async throws {
        let count = 1_250
        var lines = ["#EXTM3U"]
        lines.reserveCapacity(count * 2 + 1)
        for index in 0..<count {
            lines.append("#EXTINF:-1,Station \(index)")
            lines.append("https://stream.example.com/station-\(index).mp3")
        }
        let file = try write(lines.joined(separator: "\n"), to: "large.m3u")
        let model = RadioBatchImportModel()

        await model.loadFile(at: file, existing: [])

        XCTAssertEqual(model.candidates.count, count)
        XCTAssertEqual(model.selection.count, count)
        XCTAssertEqual(model.candidates.last?.name, "Station \(count - 1)")
        let last = try XCTUnwrap(model.candidates.last)
        XCTAssertTrue(model.selection.contains(last.id))
        XCTAssertNil(model.errorMessage)

        let url = folder.appendingPathComponent("radio-library.json")
        let store = RadioStationsStore(storeURL: url)
        let added = try XCTUnwrap(model.commitSelection(store: store))
        XCTAssertEqual(added.count, count)
        let lastID = try XCTUnwrap(added.last?.id)
        let restored = RadioStationsStore(storeURL: url)
        XCTAssertEqual(restored.stations.count, count)
        XCTAssertEqual(restored.station(id: lastID)?.name, last.name)
        XCTAssertEqual(restored.stations(withIDs: added.map(\.id)).map(\.id), added.map(\.id))
    }

    func testOneTimeImportHonorsExplicitlySelectedDuplicate() throws {
        let model = RadioBatchImportModel()
        let stream = "https://stream.example.com/one"
        let store = RadioStationsStore(storeURL: folder.appendingPathComponent("stations.json"))
        store.add(RadioStation(name: "Original", streamURL: stream))
        model.reparse("#EXTM3U\n#EXTINF:-1,Copy\n" + stream, existing: store.stations)
        let duplicate = try XCTUnwrap(model.candidates.first)
        XCTAssertTrue(model.selection.isEmpty)
        model.toggle(duplicate)
        let added = try XCTUnwrap(model.commitSelection(store: store))
        XCTAssertEqual(added.map(\.name), ["Copy"])
        XCTAssertEqual(store.stations.count, 2)
    }

    func testLargeURLPlaylistOverOneThousandEntriesAllowsSubscribing() {
        let count = 1_250
        var candidates = (0..<count).map { index in
            RadioImportCandidate(
                name: "Station \(index)",
                urlString: "https://stream.example.com/s\(index).mp3",
                status: .playable,
                logoURLString: nil,
                homepageURLString: nil,
                logoSource: nil,
                groupTitle: nil
            )
        }
        let duplicate = RadioImportCandidate(
            name: "Station 0 Duplicate",
            urlString: "https://stream.example.com/s0.mp3",
            status: .duplicate,
            logoURLString: nil,
            homepageURLString: nil,
            logoSource: nil,
            groupTitle: nil
        )
        let invalid = RadioImportCandidate(
            name: "Broken",
            urlString: "ftp://invalid.example.com/stream",
            status: .invalid,
            logoURLString: nil,
            homepageURLString: nil,
            logoSource: nil,
            groupTitle: nil
        )
        candidates.append(duplicate)
        candidates.append(invalid)

        let model = RadioBatchImportModel()
        model.entry = .url
        model.fetchedPlaylistURL = "https://lists.example.com/large-\(UUID().uuidString).m3u"
        model.applyCandidates(candidates)
        model.subscribesToList = true
        model.syncSelectionForSubscriptionToggle(true)

        XCTAssertTrue(model.showsSubscriptionCard)
        XCTAssertTrue(model.isSubscribing)
        XCTAssertTrue(model.canAdd)
        XCTAssertEqual(model.selection.count, count)
        XCTAssertTrue(model.selection.contains(candidates[count - 1].id))
        XCTAssertTrue(model.isSelectable(candidates[count - 1]))
        XCTAssertFalse(model.isSelectable(duplicate))
        XCTAssertFalse(model.isSelectable(invalid))

        model.selection = []
        XCTAssertTrue(model.canAdd)
    }

    private func write(_ text: String, to name: String) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        return url
    }
}
