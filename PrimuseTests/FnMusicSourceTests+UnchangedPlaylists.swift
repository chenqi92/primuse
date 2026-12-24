import Foundation
import os
import PrimuseKit
import XCTest
@testable import Primuse

extension FnMusicSourceTests {
    /// 没变过的歌单只花清单那一次请求;读明细的每一次请求都经过「在后台要不要歇」那一处。
    func testUnchangedPlaylistsCostOnlyTheIndexAndEveryPagePassesTheRest() async throws {
        let source = makeSource()
        let host = await source.sourceID
        let ids = ["harbor", "compass", "lantern"]
        FnMusicSourceURLProtocol.setPlaylists(ids.map {
            ["guid": $0, "name": "List \($0)", "trackCount": 1, "updatedAt": 1_700_000_000]
        }, host: host)
        for id in ids {
            FnMusicSourceURLProtocol.setPlaylistTracks([["guid": "track-\(id)", "title": "Track \(id)"]], playlistID: id, host: host)
        }
        let known = try await source.fetchServerPlaylists().indexFingerprints
        XCTAssertEqual(Set(known.keys), Set(ids))

        func read(_ isUnchanged: @escaping ServerPlaylistUnchangedCheck) async throws -> (ServerPlaylistSnapshot, requests: Int) {
            let requests = OSAllocatedUnfairLock(initialState: 0)
            let snapshot = try await LibraryPasses.readingServerPages(rest: { requests.withLock { $0 += 1 } }) {
                try await source.fetchServerPlaylists(isUnchanged: isUnchanged, progress: { _ in })
            }
            return (snapshot, requests.withLock { $0 })
        }
        let full = try await read { _, _ in false }
        XCTAssertEqual(full.0.playlists.map(\.id), ids)
        XCTAssertTrue(full.0.unchangedPlaylistIDs.isEmpty)
        let skipped = try await read { known[$0] == $1 }
        XCTAssertEqual(skipped.0.playlists.count, 0)
        XCTAssertEqual(skipped.0.unchangedPlaylistIDs, Set(ids))
        XCTAssertTrue(skipped.0.failedPlaylistIDs.isEmpty)
        XCTAssertEqual(full.requests - skipped.requests, ids.count, "one request per playlist saved")
        XCTAssertLessThanOrEqual(skipped.requests, 2, "the index, and the version line for the log")
        await source.disconnect()
    }

    /// 配了多条线路的源经代理转发,同样跳得过。
    func testTheRoutedConnectorCanSkipToo() {
        XCTAssertTrue(RoutedFnMusicConnector.self is any UnchangedServerPlaylistSkippingConnector.Type)
    }
}
