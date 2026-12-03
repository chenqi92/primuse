import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 艺人显示名在读的时候填缓存。视图 body 里读到一首没缓存的歌就会写它,所以缓存不能被观察:
/// 写被观察的属性会让 SwiftUI 在更新途中断言崩溃(首页「为你推荐」卡片)。显示名仍要跟着设置刷新。
@MainActor
final class ArtistDisplayNameObservationTests: XCTestCase {
    private func makeLibrary() -> (MusicLibrary, URL) {
        let storage = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        return (MusicLibrary(storageDirectory: storage, artistNameConfiguration: .defaultValue), storage)
    }

    private func song(_ id: String, artist: String) -> Song {
        Song(id: id, title: id, artistName: artist, fileFormat: .mp3, filePath: "/\(id).mp3", sourceID: "test")
    }

    func testFillingTheCacheDoesNotInvalidateViewsThatReadANameAlready() {
        let (library, storage) = makeLibrary()
        defer { try? FileManager.default.removeItem(at: storage) }
        let shown = song("shown", artist: "Alpha")
        let next = song("next", artist: "Beta")
        _ = library.artistDisplayName(for: shown)

        let invalidated = expectation(description: "A cache fill must not invalidate observers")
        invalidated.isInverted = true
        withObservationTracking {
            _ = library.artistDisplayName(for: shown)
        } onChange: {
            invalidated.fulfill()
        }

        // 另一张卡片的 body 读到一首没缓存的歌:缓存在这里被写。
        XCTAssertEqual(library.artistDisplayName(for: next), "Beta")
        library.invalidateArtistDisplayNameCache()
        XCTAssertEqual(XCTWaiter.wait(for: [invalidated], timeout: 0.1), .completed)
    }

    func testChangingTheArtistNameSettingStillRefreshesViews() {
        let (library, storage) = makeLibrary()
        defer { try? FileManager.default.removeItem(at: storage) }
        let shown = song("shown", artist: "Alpha")
        _ = library.artistDisplayName(for: shown)

        let refreshed = expectation(description: "Views follow the artist name setting")
        withObservationTracking {
            _ = library.artistDisplayName(for: shown)
        } onChange: {
            refreshed.fulfill()
        }

        var configuration = ArtistNameConfiguration.defaultValue
        configuration.displaySeparator = " + "
        library.artistNameConfiguration = configuration
        library.invalidateArtistDisplayNameCache()
        XCTAssertEqual(XCTWaiter.wait(for: [refreshed], timeout: 0.1), .completed)
    }
}
