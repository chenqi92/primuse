import CryptoKit
import PrimuseKit
import UIKit
import XCTest
@testable import Primuse

/// 歌记着的封面存在本机、那个文件却没了:不去问音乐源,从歌曲自己的文件里读回来一次;用户挑过的只放回他挑的那一张。
@MainActor
final class MissingLocalCoverRecoveryTests: XCTestCase {
    override func setUp() async throws {
        // 第一次判定网络算一次变化,没读成的会因此再试一次:先等它过去。
        await NetworkMonitor.shared.waitForInitialPath()
        MetadataBackfillService.readsMissingCoversInAnyConditionsForTesting = true
    }

    override func tearDown() async throws {
        MetadataBackfillService.readsMissingCoversInAnyConditionsForTesting = false
        CachedArtworkView.purgeDecodedImageCache()
    }

    func testNamesTheCoverStoreGaveItselfNeverReachTheSource() async throws {
        let source = MusicSource(id: UUID().uuidString, name: "Harbor drive", type: .baiduPan)
        let connector = CoverFileConnector(sourceID: source.id)
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
        let hash = String(repeating: "c", count: 64)
        let names = StoredArtworkOrigin.allCases.map { "\($0.rawValue)-\(hash).jpg" }
            + [String(repeating: "0a", count: 16) + ".jpg"]
        for purpose in [ArtworkFetchPurpose.thumbnail, .fullResolution, .originalAnimation] {
            for name in names {
                let data = await manager.artworkData(
                    for: name, sourceID: source.id, maximumBytes: 1_000_000, purpose: purpose
                )
                XCTAssertNil(data)
            }
        }
        var requests = await connector.artworkRequests
        XCTAssertEqual(requests, [])

        _ = await manager.artworkData(for: "/Harbor/cover.jpg", sourceID: source.id, maximumBytes: 1_000_000)
        requests = await connector.artworkRequests
        XCTAssertEqual(requests, ["/Harbor/cover.jpg"], "Pictures that live on the source are still asked for")
    }

    func testMissingEmbeddedCoverIsReadFromTheFileOnceAndStaysOnTheRow() async throws {
        let cover = try picture()
        let fixture = try await makeFixture(files: ["/Harbor/paper boat.mp3": mp3(cover: cover)], cover: .embedded, of: cover)
        let song = fixture.songs[0], reference = fixture.reference
        let announced = expectation(forNotification: .primuseArtworkDidCache, object: nil) { note in
            CachedArtworkView.announcesCover(reference, in: note)
        }

        let first = await fixture.recover(song)
        XCTAssertEqual(first, cover)
        await fulfillment(of: [announced], timeout: 5)
        XCTAssertEqual(fixture.assets.readCoverData(named: reference), cover)
        XCTAssertEqual(fixture.library.storedSong(id: song.id)?.coverArtFileName, reference)
        let reads = await fixture.connector.fileReads
        XCTAssertFalse(reads.isEmpty)

        let second = await fixture.recover(song)
        XCTAssertEqual(second, cover)
        let readsAfterwards = await fixture.connector.fileReads
        XCTAssertEqual(readsAfterwards, reads, "The restored picture is on this device again")
        let requests = await fixture.connector.artworkRequests
        XCTAssertEqual(requests, [])
    }

    func testAnAlbumReadsItsMissingCoverFromOneFile() async throws {
        let cover = try picture()
        let files = Dictionary(uniqueKeysWithValues: (1...4).map { ("/Harbor/track \($0).mp3", mp3(cover: cover)) })
        let fixture = try await makeFixture(files: files, cover: .embedded, of: cover)
        let found = await withTaskGroup(of: Data?.self, returning: [Data?].self) { group in
            for song in fixture.songs { group.addTask { await fixture.recover(song) } }
            var found: [Data?] = []
            for await data in group { found.append(data) }
            return found
        }
        XCTAssertEqual(found, Array(repeating: cover, count: 4))
        let reads = await fixture.connector.fileReads
        XCTAssertEqual(Set(reads).count, 1)
    }

    func testAFailedReadWaitsForTheNetworkToChange() async throws {
        let cover = try picture()
        let fixture = try await makeFixture(files: ["/Harbor/paper boat.mp3": mp3(cover: cover)], cover: .embedded, of: cover)
        let song = fixture.songs[0]
        await fixture.connector.setFailure(.timedOut)
        for _ in 0..<3 {
            let answer = await fixture.recover(song)
            XCTAssertNil(answer)
        }
        var reads = await fixture.connector.fileReads
        XCTAssertEqual(reads.count, 1, "Showing the row again must not read the file again")
        XCTAssertEqual(fixture.library.storedSong(id: song.id)?.coverArtFileName, fixture.reference)

        await fixture.connector.setFailure(nil)
        let sameNetwork = await fixture.recover(song)
        XCTAssertNil(sameNetwork)
        NetworkMonitor.shared.simulatePathGenerationBumpForTesting()
        let otherNetwork = await fixture.recover(song)
        XCTAssertEqual(otherNetwork, cover)
        reads = await fixture.connector.fileReads
        XCTAssertGreaterThan(reads.count, 1)
    }

    /// 连接中途断了说明不了什么:界面和别的封面一样,过一小会儿就再问。
    func testADroppedConnectionIsAskedAgainSoon() async throws {
        let cover = try picture()
        let fixture = try await makeFixture(files: ["/Harbor/paper boat.mp3": mp3(cover: cover)], cover: .embedded, of: cover)
        await fixture.connector.setFailure(.networkConnectionLost)
        let answer = await fixture.recover(fixture.songs[0])
        XCTAssertNil(answer)
        XCTAssertEqual(
            SourceArtworkFailureRetention.shared.suppressionInterval(sourceID: fixture.source.id, reference: fixture.reference),
            SourceArtworkFailureRetention.interruptedTransferInterval
        )
    }

    func testAskingForACoverAgainDoesNotWait() async throws {
        let cover = try picture()
        let fixture = try await makeFixture(files: ["/Harbor/paper boat.mp3": mp3(cover: cover)], cover: .embedded, of: cover)
        let song = fixture.songs[0]
        await fixture.connector.setFailure(.timedOut)
        let failed = await fixture.recover(song)
        XCTAssertNil(failed)
        await fixture.connector.setFailure(nil)
        let shown = await fixture.recover(song)
        XCTAssertNil(shown, "Showing the row again waits for a while")
        let asked = await fixture.recover(song, isExplicit: true)
        XCTAssertEqual(asked, cover)
    }

    /// 「下载全部封面和歌词」是用户点的:刚才没读成的,网络没变也再读一次。
    func testDownloadingAllCoversTriesTheFailedOnesAgain() async throws {
        let cover = try picture()
        let fixture = try await makeFixture(
            files: ["/Harbor/paper boat.mp3": mp3(cover: cover)], cover: .embedded, of: cover, assets: .shared
        )
        let song = fixture.songs[0]
        CachedArtworkView.missingCoverServiceForTesting = fixture.backfill
        defer {
            CachedArtworkView.missingCoverServiceForTesting = nil
            forgetSharedCover(cover, song: song)
        }
        await fixture.connector.setFailure(.timedOut)
        let missing = await fixture.show(song)
        XCTAssertNil(missing)
        await fixture.connector.setFailure(nil)

        fixture.manager.startCompanionAssetDownload(.init(
            coverGroups: [[song]], lyricsSongs: [], existingCoverCount: 0, existingCoverBytes: 0
        ))
        let deadline = Date().addingTimeInterval(10)
        while fixture.manager.companionAssetProgress != nil, Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(fixture.manager.lastCompanionAssetResult?.coversSaved, 1)
        XCTAssertTrue(MetadataAssetStore.shared.hasReadableCoverFile(named: fixture.reference))
    }

    /// 几个小时的整本有声书,样本表有好几 MB,封面排在它后面:只读封面那一段。
    func testALongAudiobooksCoverComesBackWithoutReadingItsSampleTables() async throws {
        let cover = try picture()
        let book = audiobook(cover: cover, sampleTableByteCount: 8 * 1024 * 1024)
        let fixture = try await makeFixture(files: ["/Harbor/a long tale.m4b": book], cover: .embedded, of: cover)
        let song = fixture.songs[0]
        let answer = await fixture.recover(song)
        XCTAssertEqual(answer, cover)
        XCTAssertEqual(fixture.library.storedSong(id: song.id)?.coverArtFileName, fixture.reference)
        let byteCount = await fixture.connector.bytesRead
        XCTAssertLessThan(byteCount, 1_000_000)
    }

    /// 标签大得不为露一次面去读的,不能当成没有封面:引用留着,也不记成「不再找」。整个文件到了手边再取。
    func testACoverTooFarIntoTheTagsIsNotTakenForAMissingOne() async throws {
        let cover = try picture()
        let file = mp3(cover: cover, bytesBeforeCover: 5 * 1024 * 1024)
        let fixture = try await makeFixture(files: ["/Harbor/paper boat.mp3": file], cover: .embedded, of: cover)
        let song = fixture.songs[0]
        for _ in 0..<2 {
            let answer = await fixture.recover(song)
            XCTAssertNil(answer)
        }
        let reads = await fixture.connector.fileReads
        XCTAssertEqual(reads.count, 1, "The oversized tag is not downloaded, nor looked at again")
        XCTAssertNil(fixture.backfill.missingCovers.dropping)
        XCTAssertEqual(fixture.library.storedSong(id: song.id)?.coverArtFileName, fixture.reference)
        XCTAssertFalse(fixture.backfill.artworkGivenUpIDs.contains(song.id))

        let cached = fixture.manager.cacheURL(for: song)
        addTeardownBlock { try? FileManager.default.removeItem(at: cached.deletingLastPathComponent()) }
        try file.write(to: cached)
        let found = await fixture.recover(song)
        XCTAssertEqual(found, cover)
        let readsAfterwards = await fixture.connector.fileReads
        XCTAssertEqual(readsAfterwards, reads)
    }

    /// 图本身就大得不为露一次面去读:一段都不下载,引用和记号都不动。
    func testAPictureTooBigToFetchLeavesTheSongAsItIs() async throws {
        let huge = Data(repeating: 7, count: 5_000_000)
        let book = audiobook(cover: huge, sampleTableByteCount: 1_000_000)
        let fixture = try await makeFixture(files: ["/Harbor/a long tale.m4b": book], cover: .embedded, of: huge)
        let song = fixture.songs[0]
        let answer = await fixture.recover(song)
        XCTAssertNil(answer)
        let byteCount = await fixture.connector.bytesRead
        XCTAssertLessThan(byteCount, 1_000_000)
        XCTAssertNil(fixture.backfill.missingCovers.dropping)
        XCTAssertEqual(fixture.library.storedSong(id: song.id)?.coverArtFileName, fixture.reference)
        XCTAssertFalse(fixture.backfill.artworkGivenUpIDs.contains(song.id))
    }

    /// 只有放标签的地方看全了才说得准没有封面。
    func testOnlyAWholeLookAtTheTagsMeansThereIsNoCover() async throws {
        let cover = try picture()
        let bareSong = mp3(cover: nil), book = audiobook(cover: cover, sampleTableByteCount: 1_000_000)
        func search(_ file: Data, _ format: AudioFormat, byteCount: Int) async throws -> EmbeddedCoverSearch {
            let song = Song(
                id: "look", title: "Paper boat", fileFormat: format, filePath: "/Harbor/look.\(format.rawValue)",
                sourceID: "drive", fileSize: Int64(byteCount)
            )
            return try await ArtworkFetchService.searchEmbeddedCover(for: song) { offset, length in
                file.subdata(in: min(Int(offset), file.count)..<min(Int(offset + length), file.count))
            }
        }
        let whole = try await search(bareSong, .mp3, byteCount: bareSong.count)
        XCTAssertEqual(whole, .absent)
        let known = try await search(book, .m4a, byteCount: book.count)
        XCTAssertEqual(known, .found(cover))
        // 曲库里没有记文件大小的,只看得到开头。
        let unknown = try await search(book, .m4a, byteCount: 0)
        XCTAssertEqual(unknown, .incomplete)
    }

    func testAFileWithoutACoverLetsGoOfTheDeadReference() async throws {
        let fixture = try await makeFixture(
            files: ["/Harbor/paper boat.mp3": mp3(cover: nil)], cover: .scraped, of: picture()
        )
        let song = fixture.songs[0]
        let answer = await fixture.recover(song)
        XCTAssertNil(answer)
        await fixture.backfill.missingCovers.dropping?.value
        let stored = try XCTUnwrap(fixture.library.storedSong(id: song.id))
        XCTAssertNil(stored.coverArtFileName, "Scraping and playback only fill covers of songs without one")
        XCTAssertTrue(fixture.backfill.artworkGivenUpIDs.contains(song.id))
        let reads = await fixture.connector.fileReads
        _ = await fixture.recover(song)
        let readsAfterwards = await fixture.connector.fileReads
        XCTAssertEqual(readsAfterwards, reads)
    }

    /// 刮来的封面只存在这台设备上,文件又早就看全了、里面没有:不为它再下载一遍文件头尾。
    func testAScrapedCoverKnownToBeNowhereElseIsLetGoWithoutReading() async throws {
        let cover = try picture()
        let fixture = try await makeFixture(files: ["/Harbor/paper boat.mp3": mp3(cover: nil)], cover: .scraped, of: cover)
        let song = fixture.songs[0]
        await fixture.assets.noteCoverOnlyInApp(reference: fixture.reference, songID: song.id)
        fixture.markAsHoldingNoCover(song)
        let answer = await fixture.recover(song)
        XCTAssertNil(answer)
        await fixture.backfill.missingCovers.dropping?.value
        XCTAssertNil(fixture.library.storedSong(id: song.id)?.coverArtFileName)
        let reads = await fixture.connector.fileReads
        XCTAssertEqual(reads, [])
    }

    /// 「文件里没有封面」的记号可能是读到封面之前留下的:封面当初是从文件里来的,照样去读。
    func testAnEmbeddedCoverIsReadDespiteAnOldMark() async throws {
        let cover = try picture()
        let fixture = try await makeFixture(files: ["/Harbor/paper boat.mp3": mp3(cover: cover)], cover: .embedded, of: cover)
        fixture.markAsHoldingNoCover(fixture.songs[0])
        let answer = await fixture.recover(fixture.songs[0])
        XCTAssertEqual(answer, cover)
    }

    func testAnAutomaticCoverFollowsThePictureNowInTheFile() async throws {
        let current = try picture()
        let fixture = try await makeFixture(
            files: ["/Harbor/paper boat.mp3": mp3(cover: current)], cover: .embedded, of: picture()
        )
        let song = fixture.songs[0]
        let answer = await fixture.recover(song)
        XCTAssertEqual(answer, current)
        let reference = "embedded-\(contentID(current)).jpg"
        XCTAssertEqual(fixture.library.storedSong(id: song.id)?.coverArtFileName, reference)
        XCTAssertEqual(fixture.assets.readCoverData(named: reference), current)
    }

    func testACoverPickedByHandIsNeverExchangedForAnother() async throws {
        let chosen = try picture(), inFile = try picture()
        let fixture = try await makeFixture(files: ["/Harbor/paper boat.mp3": mp3(cover: inFile)], cover: .selected, of: chosen)
        let song = fixture.songs[0]
        for _ in 0..<2 {
            let answer = await fixture.recover(song)
            XCTAssertNil(answer)
        }
        XCTAssertEqual(fixture.library.storedSong(id: song.id)?.coverArtFileName, fixture.reference)
        let reads = await fixture.connector.fileReads
        XCTAssertEqual(reads.count, 1)
        // 每天那一趟也不摘:摘掉之后会换成文件里的那张。
        await fixture.backfill.reopenSongsWithUnreadableCoverFiles()
        XCTAssertEqual(fixture.library.storedSong(id: song.id)?.coverArtFileName, fixture.reference)
    }

    func testACoverPickedByHandComesBackWhenTheFileHoldsTheSamePicture() async throws {
        let chosen = try picture()
        let fixture = try await makeFixture(files: ["/Harbor/paper boat.mp3": mp3(cover: chosen)], cover: .selected, of: chosen)
        let answer = await fixture.recover(fixture.songs[0])
        XCTAssertEqual(answer, chosen)
        XCTAssertTrue(fixture.assets.hasReadableCoverFile(named: fixture.reference))
    }

    /// 更早的文件名不说封面是谁挑的,那时只换封面也不留手改的标记:文件里是别的图就什么也不动。
    func testACoverUnderAnOlderNameIsNeverExchangedForAnother() async throws {
        let lost = try picture(), inFile = try picture()
        let fixture = try await makeFixture(files: ["/Harbor/paper boat.mp3": mp3(cover: inFile)], cover: .embedded, of: inFile)
        let song = try fixture.giveOlderCover(lost, contentID: contentID(lost), to: fixture.songs[0])
        XCTAssertNil(song.userMetadataEditedAt)
        let name = try XCTUnwrap(song.coverArtFileName)
        for _ in 0..<2 {
            let answer = await fixture.recover(song, named: name)
            XCTAssertNil(answer)
        }
        XCTAssertNil(fixture.backfill.missingCovers.dropping)
        XCTAssertEqual(fixture.library.storedSong(id: song.id)?.coverArtFileName, name)
        XCTAssertFalse(fixture.backfill.artworkGivenUpIDs.contains(song.id))
        let reads = await fixture.connector.fileReads
        XCTAssertEqual(reads.count, 1)
    }

    /// 当初就是从文件里读来的,图还在文件里:照样找得回来,这一行不用改。
    func testAnAutomaticCoverUnderAnOlderNameComesBack() async throws {
        let cover = try picture()
        let fixture = try await makeFixture(files: ["/Harbor/paper boat.mp3": mp3(cover: cover)], cover: .embedded, of: cover)
        let song = try fixture.giveOlderCover(cover, contentID: contentID(cover), to: fixture.songs[0])
        let name = try XCTUnwrap(song.coverArtFileName)
        let answer = await fixture.recover(song, named: name)
        XCTAssertEqual(answer, cover)
        XCTAssertEqual(fixture.assets.readCoverData(named: name), cover)
        XCTAssertEqual(fixture.library.storedSong(id: song.id)?.coverArtFileName, name)
    }

    /// 用户挑过的封面在本机另有一份缩小过的:用它,不读文件。
    func testAPickedCoverComesBackFromItsSmallerCopy() async throws {
        let picked = try picture(), copy = try picture(), inFile = try picture()
        let fixture = try await makeFixture(files: ["/Harbor/paper boat.mp3": mp3(cover: inFile)], cover: .embedded, of: inFile)
        let portable = try XCTUnwrap(fixture.assets.storeCustomArtworkSync(copy))
        let original = contentID(picked), id = fixture.songs[0].id
        fixture.backfill.missingCovers.chosenCover = { _ in .image(original: original, portable: portable) }
        fixture.backfill.missingCovers.songsWithChosenCovers = { [id] }
        // 曲库是从别的设备来的:只有更早的文件名,连指着图的小文件也没有。
        var song = fixture.songs[0]
        let name = fixture.assets.expectedCoverFileName(for: song.id)
        song.coverArtFileName = name
        fixture.library.replaceSong(song)
        // 每天那一趟也不摘,摘掉之后会换成文件里的那张。
        await fixture.library.waitForCatalogMirror()
        await fixture.backfill.reopenSongsWithUnreadableCoverFiles()
        XCTAssertEqual(fixture.library.storedSong(id: song.id)?.coverArtFileName, name)

        let answer = await fixture.recover(song, named: name)
        XCTAssertEqual(answer, copy)
        let reference = "selected-\(portable).jpg"
        XCTAssertEqual(fixture.library.storedSong(id: song.id)?.coverArtFileName, reference)
        XCTAssertEqual(fixture.assets.readCoverData(named: reference), copy)
        let reads = await fixture.connector.fileReads
        XCTAssertEqual(reads, [])
    }

    /// 本机没有那一份时向 iCloud 要一次;没要成的不记成没有,也不会每露一次面都再要。
    func testAPickedCoverIsAskedOfICloudOnce() async throws {
        let picked = try picture(), copy = try picture(), inFile = try picture()
        let fixture = try await makeFixture(files: ["/Harbor/paper boat.mp3": mp3(cover: inFile)], cover: .selected, of: picked)
        let song = fixture.songs[0], cloud = PickedCoverCloud()
        let original = contentID(picked), portable = contentID(copy)
        fixture.backfill.missingCovers.chosenCover = { _ in .image(original: original, portable: portable) }
        fixture.backfill.missingCovers.downloadChosenCover = { try await cloud.download($0) }
        for _ in 0..<2 {
            let answer = await fixture.recover(song)
            XCTAssertNil(answer)
        }
        var requests = await cloud.requests
        XCTAssertEqual(requests, [portable])
        XCTAssertEqual(fixture.library.storedSong(id: song.id)?.coverArtFileName, fixture.reference)

        await cloud.hold(copy)
        NetworkMonitor.shared.simulatePathGenerationBumpForTesting()
        let answer = await fixture.recover(song)
        XCTAssertEqual(answer, copy)
        requests = await cloud.requests
        XCTAssertEqual(requests, [portable, portable])
        XCTAssertEqual(fixture.library.storedSong(id: song.id)?.coverArtFileName, "selected-\(portable).jpg")
    }

    /// 界面上的整条路:没有向源要封面,文件只读一次,第二次露面直接从本机显示。
    func testTheLoaderShowsTheCoverReadBackFromTheFile() async throws {
        let cover = try picture()
        let fixture = try await makeFixture(
            files: ["/Harbor/paper boat.mp3": mp3(cover: cover)], cover: .embedded, of: cover, assets: .shared
        )
        let song = fixture.songs[0]
        CachedArtworkView.missingCoverServiceForTesting = fixture.backfill
        defer {
            CachedArtworkView.missingCoverServiceForTesting = nil
            forgetSharedCover(cover, song: song)
        }

        await fixture.connector.setFailure(.timedOut)
        for _ in 0..<2 {
            let missing = await fixture.show(song)
            XCTAssertNil(missing)
        }
        var reads = await fixture.connector.fileReads
        XCTAssertEqual(reads.count, 1)

        await fixture.connector.setFailure(nil)
        NetworkMonitor.shared.simulatePathGenerationBumpForTesting()
        let shown = await fixture.show(song)
        XCTAssertNotNil(shown)
        reads = await fixture.connector.fileReads
        CachedArtworkView.purgeDecodedImageCache()
        let shownAgain = await fixture.show(song)
        XCTAssertNotNil(shownAgain)
        let readsAfterwards = await fixture.connector.fileReads
        XCTAssertEqual(readsAfterwards, reads)
        let requests = await fixture.connector.artworkRequests
        XCTAssertEqual(requests, [])
    }

    /// iCloud 送来的图按歌另存着一份。小图用它就够,不读文件;大图读不回原图时才拿它顶着。
    func testTheCopyFromICloudIsUsedBeforeReadingTheFile() async throws {
        let original = try picture(), copy = try picture()
        let fixture = try await makeFixture(
            files: ["/Harbor/paper boat.mp3": mp3(cover: original)], cover: .embedded, of: original, assets: .shared
        )
        let song = fixture.songs[0]
        CachedArtworkView.missingCoverServiceForTesting = fixture.backfill
        defer {
            CachedArtworkView.missingCoverServiceForTesting = nil
            forgetSharedCover(original, song: song)
            forgetSharedCover(copy, song: song)
        }
        await MetadataAssetStore.shared.cacheCover(copy, forSongID: song.id)
        await fixture.connector.setFailure(.timedOut)

        let small = await fixture.missingCover(song, copyIsEnough: true)
        XCTAssertEqual(small?.data, copy)
        var reads = await fixture.connector.fileReads
        XCTAssertEqual(reads, [])

        let large = await fixture.missingCover(song, copyIsEnough: false)
        XCTAssertEqual(large?.data, copy)
        XCTAssertEqual(large?.isStandIn, true)
        reads = await fixture.connector.fileReads
        XCTAssertEqual(reads.count, 1)

        await fixture.connector.setFailure(nil)
        NetworkMonitor.shared.simulatePathGenerationBumpForTesting()
        let restored = await fixture.missingCover(song, copyIsEnough: false)
        XCTAssertEqual(restored?.data, original)
        XCTAssertEqual(restored?.isStandIn, false)
    }

    // MARK: - Fixtures

    @MainActor
    private struct Fixture {
        let source: MusicSource
        let connector: CoverFileConnector
        let manager: SourceManager
        let library: MusicLibrary
        let assets: MetadataAssetStore
        let backfill: MetadataBackfillService
        let songs: [Song]
        let reference: String

        func recover(_ song: Song, named name: String? = nil, isExplicit: Bool = false) async -> Data? {
            guard case .found(let data) = await backfill.recoverMissingCover(
                named: name ?? reference, songID: song.id, sourceID: source.id, isExplicit: isExplicit
            ) else { return nil }
            return data
        }

        /// 读标签时看全了这份文件,没有封面。
        func markAsHoldingNoCover(_ song: Song) {
            backfill.artworkGivenUpIDs.insert(song.id)
            backfill.noteArtworkMissDisposition(songID: song.id, awaitsPlayback: false)
        }

        /// 换成更早的版本存下的封面:文件名只认歌曲。指着图的小文件还在,图已经被空间上限清掉。
        func giveOlderCover(_ cover: Data, contentID: String, to song: Song) throws -> Song {
            assets.storeCoverSync(cover, for: song.id)
            let content = assets.artworkContentDirectoryURL
            try FileManager.default.removeItem(at: content.appendingPathComponent("\(contentID).jpg"))
            try Data().write(to: content.appendingPathComponent("\(contentID).evicted"))
            var row = song
            row.coverArtFileName = assets.expectedCoverFileName(for: song.id)
            library.replaceSong(row)
            return row
        }

        func show(_ song: Song) async -> UIImage? {
            await CachedArtworkView.resolveImage(
                coverRef: reference, songID: song.id, size: 44, sourceID: source.id,
                filePath: song.filePath, fileFormat: song.fileFormat, sourceManager: manager
            )
        }

        func missingCover(_ song: Song, copyIsEnough: Bool) async -> CachedArtworkView.MissingCover? {
            await CachedArtworkView.missingCover(
                named: reference, songID: song.id, sourceID: source.id, filePath: song.filePath,
                fileFormat: song.fileFormat, sourceManager: manager, copyIsEnough: copyIsEnough
            )
        }
    }

    /// 一个按段读文件的网盘源、一间临时曲库,每个文件一首歌,都记着同一张不在本机的封面。
    private func makeFixture(
        files: [String: Data], cover origin: StoredArtworkOrigin, of cover: Data, assets: MetadataAssetStore? = nil
    ) async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let source = MusicSource(id: UUID().uuidString, name: "Harbor drive", type: .baiduPan)
        let connector = CoverFileConnector(sourceID: source.id, files: files)
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
        let library = closingAtTeardown(MusicLibrary(storageDirectory: root.appendingPathComponent("library")))
        await library.whenReady()
        let reference = "\(origin.rawValue)-\(contentID(cover)).jpg"
        let songs = files.sorted { $0.key < $1.key }.map { path, data in
            Song(
                id: UUID().uuidString, title: "Paper boat", artistName: "Paper Lanterns", duration: 180,
                fileFormat: AudioFormat.from(fileExtension: (path as NSString).pathExtension) ?? .mp3,
                filePath: path, sourceID: source.id, fileSize: Int64(data.count), coverArtFileName: reference
            )
        }
        await library.addSongsAndWaitForCatalog(songs)
        let assets = assets ?? MetadataAssetStore(storageDirectory: root.appendingPathComponent("assets"))
        let backfill = stoppingAtTeardown(MetadataBackfillService(
            library: library, sourceManager: manager, backfillableSourceIDs: { [source.id] },
            storageDirectory: root.appendingPathComponent("backfill"), artworkStore: assets
        ))
        return Fixture(
            source: source, connector: connector, manager: manager, library: library, assets: assets,
            backfill: backfill, songs: songs, reference: reference
        )
    }

    private func forgetSharedCover(_ cover: Data, song: Song) {
        let assets = MetadataAssetStore.shared, id = contentID(cover)
        assets.invalidateCoverCacheSync(forSongID: song.id)
        for url in [
            assets.artworkDirectoryURL.appendingPathComponent("embedded-\(id).jpg"),
            assets.artworkContentDirectoryURL.appendingPathComponent("\(id).jpg"),
        ] { try? FileManager.default.removeItem(at: url) }
    }

    private func contentID(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// 每次一种颜色,互不相同。
    private func picture() throws -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let color = UIColor(
            red: .random(in: 0...1), green: .random(in: 0...1), blue: .random(in: 0...1), alpha: 1
        )
        let size = CGSize(width: 48 + Int.random(in: 0..<16), height: 48)
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            color.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
        return try XCTUnwrap(image.pngData())
    }

    /// 一首只有标签的 MP3:ID3v2.3 标题,需要时带一张封面,封面前面还可以垫一大段。
    private func mp3(cover: Data?, bytesBeforeCover: Int = 0) -> Data {
        var frames = id3Frame("TIT2", payload: Data([0]) + Data("Paper boat".utf8))
        if bytesBeforeCover > 0 { frames.append(id3Frame("PRIV", payload: Data(count: bytesBeforeCover))) }
        if let cover {
            var payload = Data([0])
            payload.append(contentsOf: "image/png".utf8)
            payload.append(contentsOf: [0, 3, 0])
            payload.append(cover)
            frames.append(id3Frame("APIC", payload: payload))
        }
        let count = frames.count
        var file = Data([0x49, 0x44, 0x33, 3, 0, 0])
        for shift in [21, 14, 7, 0] { file.append(UInt8((count >> shift) & 127)) }
        file.append(frames)
        file.append(Data(count: 4_096))
        return file
    }

    /// 一本整本的 M4B:样本表垫到要的大小,后面才是标签和封面。
    private func audiobook(cover: Data, sampleTableByteCount: Int) -> Data {
        let handler = box("hdlr", Data(count: 8), Data("mdirappl".utf8), Data(count: 9))
        let picture = box("ilst", box("covr", box("data", Data([0, 0, 0, 14]), Data(count: 4), cover)))
        let tags = box("udta", box("meta", Data(count: 4), handler, picture))
        let track = box("trak", box("free", Data(count: sampleTableByteCount)))
        return box("ftyp", Data("M4B ".utf8), Data(count: 4), Data("M4B isom".utf8))
            + box("moov", box("mvhd", Data(count: 100)), track, tags) + box("mdat", Data(count: 64_000))
    }

    private func box(_ type: String, _ parts: Data...) -> Data {
        let payload = parts.reduce(into: Data()) { $0.append($1) }
        var result = Data()
        for shift in [24, 16, 8, 0] { result.append(UInt8(((payload.count + 8) >> shift) & 255)) }
        result.append(contentsOf: type.utf8)
        result.append(payload)
        return result
    }

    private func id3Frame(_ id: String, payload: Data) -> Data {
        var frame = Data(id.utf8)
        for shift in [24, 16, 8, 0] { frame.append(UInt8((payload.count >> shift) & 255)) }
        frame.append(contentsOf: [0, 0])
        frame.append(payload)
        return frame
    }
}

/// iCloud 上用户挑过的那张封面;没放上去之前,要它就报错。
private actor PickedCoverCloud {
    private var cover: Data?
    private(set) var requests: [String] = []

    func hold(_ data: Data) { cover = data }

    func download(_ contentID: String) throws -> Data? {
        requests.append(contentID)
        guard let cover else { throw URLError(.notConnectedToInternet) }
        return cover
    }
}

/// 按段读内存里的文件;向它要封面和读文件分开记。
private actor CoverFileConnector: MusicSourceConnector {
    let sourceID: String
    private let files: [String: Data]
    private var failure: URLError.Code?
    private(set) var artworkRequests: [String] = []
    private(set) var fileReads: [String] = []
    private(set) var bytesRead = 0

    init(sourceID: String, files: [String: Data] = [:]) {
        self.sourceID = sourceID
        self.files = files
    }

    /// nil:照常给文件。
    func setFailure(_ code: URLError.Code?) { failure = code }

    func connect() async throws {}
    func disconnect() async {}
    func listFiles(at path: String) async throws -> [RemoteFileItem] { [] }
    func localURL(for path: String) async throws -> URL { throw URLError(.unsupportedURL) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { throw URLError(.unsupportedURL) }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func fetchArtworkData(for reference: String, maximumBytes: Int, purpose: ArtworkFetchPurpose) async throws -> Data? {
        artworkRequests.append(reference)
        return nil
    }

    func fetchRange(path: String, offset: Int64, length: Int64) async throws -> Data {
        fileReads.append(path)
        if let failure { throw URLError(failure) }
        guard let file = files[path] else { throw URLError(.fileDoesNotExist) }
        let start = min(Int(offset), file.count), end = min(start + Int(length), file.count)
        bytesRead += end - start
        return file.subdata(in: start..<end)
    }
}
