import PrimuseKit
import XCTest
@testable import Primuse

/// 播放页「喜欢 / 不喜欢」合成的那一颗:按 `SongLikeState.writes(to:)` 写进真的曲库,
/// 点着轮换、长按选哪一档,一首歌都不会同时留着喜欢和不喜欢两份记录。
@MainActor
final class NowPlayingLikeDislikeTests: XCTestCase {
    private let songID = "song-1"

    func testCombinedControlNeverLeavesASongLikedAndDisliked() async throws {
        let storageDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrimuseLikeDislikeTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: storageDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: storageDirectory) }

        let library = MusicLibrary(storageDirectory: storageDirectory)
        library.addSongs([
            Song(id: songID, title: songID, fileFormat: .mp3, filePath: "/songs/remote-1.mp3", sourceID: "source-1"),
        ], affectedSourceIDs: ["source-1"])
        for _ in 0..<200 where library.musicSongs.count != 1 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(library.musicSongs.count, 1)

        // 点一下一档:都不选 → 喜欢 → 不喜欢 → 都不选 → 喜欢。标不喜欢时不切歌,所以一直是同一首。
        for expected in [SongLikeState.liked, .disliked, .neither, .liked] {
            apply(state(in: library).next(dislikeAvailable: true), to: library)
            XCTAssertEqual(state(in: library), expected)
        }

        // 长按选:从不喜欢直接选喜欢,「不喜欢」那份记录一起撤掉,之后取消喜欢也不会变回不喜欢。
        apply(.disliked, to: library)
        apply(.liked, to: library)
        XCTAssertFalse(hasDislikeRecord(in: library))
        apply(.neither, to: library)
        XCTAssertEqual(state(in: library), .neither)

        // 别的设备合并来的:喜欢盖着一份旧的不喜欢。选「都不选」两份都清掉,旧的不喜欢不会露出来。
        library.setDisliked(songID: songID, isDisliked: true)
        library.replaceLikedSongs(fromSourceID: "source-1", with: [songID])
        XCTAssertEqual(state(in: library), .liked)
        XCTAssertTrue(hasDislikeRecord(in: library))
        apply(.neither, to: library)
        XCTAssertEqual(state(in: library), .neither)
        XCTAssertFalse(hasDislikeRecord(in: library))
        XCTAssertFalse(library.isLiked(songID: songID))

        guard case .success = await library.persistNowAndWait() else {
            return XCTFail("The isolated library did not finish persistence")
        }
    }

    /// 编辑页里那一颗的图标跟「喜欢的图标」走,和喜欢键分得开。
    func testEditorSymbolFollowsTheLikeIconStyle() {
        let defaults = UserDefaults.standard
        let previous = defaults.string(forKey: LikeSymbolStyle.storageKey)
        defer {
            if let previous {
                defaults.set(previous, forKey: LikeSymbolStyle.storageKey)
            } else {
                defaults.removeObject(forKey: LikeSymbolStyle.storageKey)
            }
        }
        defaults.set(LikeSymbolStyle.heart.rawValue, forKey: LikeSymbolStyle.storageKey)
        XCTAssertEqual(NowPlayingControlAction.likeDislike.editorSymbol, "heart.circle")
        XCTAssertEqual(NowPlayingControlAction.like.editorSymbol, "heart")
        defaults.set(LikeSymbolStyle.star.rawValue, forKey: LikeSymbolStyle.storageKey)
        XCTAssertEqual(NowPlayingControlAction.likeDislike.editorSymbol, "star.circle")
        XCTAssertEqual(NowPlayingControlAction.like.editorSymbol, "star")
        XCTAssertTrue(NowPlayingControlAction.likeDislike.isOfferedInEditor)
    }

    private func state(in library: MusicLibrary) -> SongLikeState {
        SongLikeState(isLiked: library.isLiked(songID: songID), isDisliked: library.isDisliked(songID: songID))
    }

    private func hasDislikeRecord(in library: MusicLibrary) -> Bool {
        library.songIDs(forPlaylist: MusicLibrary.dislikedSongsPlaylistID).contains(songID)
    }

    /// 和播放页那一颗同样的写法:先撤后加,每一步之后都检查没有两份记录同时在。
    private func apply(_ target: SongLikeState, to library: MusicLibrary, line: UInt = #line) {
        for write in state(in: library).writes(to: target) {
            switch write {
            case .setLiked(let desired):
                library.setLiked(songID: songID, isLiked: desired, propagatesServerMutation: true)
            case .setDisliked(let desired):
                library.setDisliked(songID: songID, isDisliked: desired)
            }
            XCTAssertFalse(
                library.isLiked(songID: songID) && hasDislikeRecord(in: library),
                "Liked and disliked at once after \(write)",
                line: line
            )
        }
        XCTAssertEqual(state(in: library), target, line: line)
    }
}
