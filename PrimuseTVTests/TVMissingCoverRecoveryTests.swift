#if os(tvOS)
import CryptoKit
import PrimuseKit
import UIKit
import XCTest
@testable import PrimuseTV

/// 正在放的歌,封面文件被系统从 Caches 里清掉之后:从它自己的文件里读回来,同一张才放回去。
@MainActor
final class TVMissingCoverRecoveryTests: XCTestCase {
    func testThePlayingSongsCoverComesBackFromItsFileOnce() async throws {
        let cover = try picture(.systemTeal)
        try await withSong(cover: cover) { song, library, assets in
            let lane = MissingCoverRecoveryLane(), reads = ReadCounter()
            for _ in 0..<2 {
                await TVMissingCoverRecovery.recover(for: song, in: library, conditions: "1", assets: assets, lane: lane) {
                    await reads.add()
                    return .found(cover)
                }
            }
            let reference = try XCTUnwrap(song.coverArtFileName)
            XCTAssertEqual(assets.readCoverData(named: reference), cover)
            XCTAssertEqual(library.storedSong(id: song.id)?.coverArtFileName, reference)
            let count = await reads.count
            XCTAssertEqual(count, 1)
        }
    }

    func testAnotherPictureInTheFileLeavesTheSongAsItIs() async throws {
        let other = try picture(.systemOrange)
        try await withSong(cover: picture(.systemTeal)) { song, library, assets in
            let lane = MissingCoverRecoveryLane(), reads = ReadCounter()
            for conditions in ["1", "2"] {
                await TVMissingCoverRecovery.recover(for: song, in: library, conditions: conditions, assets: assets, lane: lane) {
                    await reads.add()
                    return .found(other)
                }
            }
            let reference = try XCTUnwrap(song.coverArtFileName)
            XCTAssertNil(assets.readCoverData(named: reference))
            XCTAssertEqual(library.storedSong(id: song.id)?.coverArtFileName, reference)
            let count = await reads.count
            XCTAssertEqual(count, 1, "The file has been looked at and has not changed")
        }
    }

    func testAFailedReadWaitsForASourceToChange() async throws {
        try await withSong(cover: picture(.systemTeal)) { song, library, assets in
            let lane = MissingCoverRecoveryLane(), reads = ReadCounter()
            for conditions in ["1", "1", "2"] {
                await TVMissingCoverRecovery.recover(for: song, in: library, conditions: conditions, assets: assets, lane: lane) {
                    await reads.add()
                    throw URLError(.timedOut)
                }
            }
            let count = await reads.count
            XCTAssertEqual(count, 2)
        }
    }

    /// 图大得不为它去读的:没有读到不等于没有,这一行不动,也不会每放一次都再读。
    func testACoverOutOfReachIsNotLookedForEveryTime() async throws {
        try await withSong(cover: picture(.systemTeal)) { song, library, assets in
            let lane = MissingCoverRecoveryLane(), reads = ReadCounter()
            for conditions in ["1", "2"] {
                await TVMissingCoverRecovery.recover(for: song, in: library, conditions: conditions, assets: assets, lane: lane) {
                    await reads.add()
                    return .incomplete
                }
            }
            let count = await reads.count
            XCTAssertEqual(count, 1)
            XCTAssertEqual(library.storedSong(id: song.id)?.coverArtFileName, song.coverArtFileName)
        }
    }

    private func withSong(
        cover: Data, _ body: (Song, MusicLibrary, MetadataAssetStore) async throws -> Void
    ) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let hash = SHA256.hash(data: cover).map { String(format: "%02x", $0) }.joined()
        let library = MusicLibrary(storageDirectory: directory.appendingPathComponent("library"))
        await library.whenReady()
        let song = Song(
            id: UUID().uuidString, title: "Paper boat", artistName: "Paper Lanterns", duration: 180, fileFormat: .flac,
            filePath: "/Harbor/paper boat.flac", sourceID: "nas", fileSize: 1_000, coverArtFileName: "embedded-\(hash).jpg"
        )
        library.addSongs([song])
        await library.waitForCatalogMirror()
        try await body(song, library, MetadataAssetStore(storageDirectory: directory.appendingPathComponent("assets")))
        await library.waitForPendingIndex()
        let catalog = library.catalogHost?.mirror.caughtUpCatalog
        await library.stopCatalogMirror()
        catalog?.close()
    }

    private func picture(_ color: UIColor) throws -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let size = CGSize(width: 48, height: 48)
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            color.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
        return try XCTUnwrap(image.pngData())
    }
}

private actor ReadCounter {
    private(set) var count = 0
    func add() { count += 1 }
}
#endif
