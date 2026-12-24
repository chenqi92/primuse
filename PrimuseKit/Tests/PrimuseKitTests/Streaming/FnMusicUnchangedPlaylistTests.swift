import Foundation
import Testing
@testable import PrimuseKit

/// 清单里没变过的歌单不读明细。
@Suite("Feiniu playlists that did not change")
struct FnMusicUnchangedPlaylistTests {
    private final class Server: @unchecked Sendable {
        private let lock = NSLock()
        private var requests: [String] = []
        private var index: [[String: Any]] = []
        private var failing: Set<String> = []

        func setIndex(_ rows: [[String: Any]]) { lock.withLock { index = rows } }
        func fail(_ playlist: String) { lock.withLock { _ = failing.insert(playlist) } }
        func takeRequests() -> [String] { lock.withLock { defer { requests = [] }; return requests } }

        func answer(_ request: FnMusicLibraryRequest) throws -> Data {
            let query = request.queryItems.first { $0.name == "playlistGUID" }?.value
            let payload: [String: Any] = try lock.withLock {
                requests.append(query.map { "\(request.path) \($0)" } ?? request.path)
                guard let query else { return ["list": index] }
                if failing.contains(query) { throw URLError(.timedOut) }
                let count = index.first { $0["guid"] as? String == query }?["trackCount"] as? Int ?? 1
                return ["list": (0..<count).map { ["guid": "\(query)-\($0)", "title": "Lantern \($0)"] }, "total": count]
            }
            return try JSONSerialization.data(withJSONObject: payload)
        }

        var client: FnMusicLibraryClient { FnMusicLibraryClient { [self] in try answer($0) } }
    }

    private static func entry(_ id: String, count: Int? = 2, updatedAt: Any? = 1_700_000_000) -> [String: Any] {
        var row: [String: Any] = ["guid": id, "name": "Harbor \(id)", "coverId": "cover-\(id)"]
        row["trackCount"] = count
        row["updatedAt"] = updatedAt
        return row
    }

    @Test func onlyTheChangedPlaylistIsReadInDetail() async throws {
        let server = Server()
        server.setIndex([Self.entry("a"), Self.entry("b"), Self.entry("c")])
        let first = try await server.client.playlists()
        #expect(first.playlists.map(\.id) == ["a", "b", "c"])
        #expect(first.unchangedPlaylistIDs.isEmpty)
        #expect(Set(first.indexFingerprints.keys) == ["a", "b", "c"])
        #expect(server.takeRequests().count == 4)

        let known = first.indexFingerprints
        server.setIndex([Self.entry("a"), Self.entry("b", count: 3), Self.entry("d")])
        let second = try await server.client.playlists(isUnchanged: { known[$0] == $1 })
        #expect(server.takeRequests() == ["/playlist/list", "/track/playlist-detail/list b", "/track/playlist-detail/list d"])
        #expect(second.playlists.map(\.id) == ["b", "d"])
        #expect(second.unchangedPlaylistIDs == ["a"], "kept, neither failed nor gone")
        #expect(second.failedPlaylistIDs.isEmpty)
        #expect(second.isIndexComplete)
    }

    @Test func aFailedPlaylistIsNotCalledUnchangedAndAnUnchangedOneIsNotCalledFailed() async throws {
        let server = Server()
        server.setIndex([Self.entry("a"), Self.entry("b")])
        let known = try await server.client.playlists().indexFingerprints
        server.setIndex([Self.entry("a"), Self.entry("b", updatedAt: 1_700_000_001)])
        server.fail("b")
        let snapshot = try await server.client.playlists(isUnchanged: { known[$0] == $1 })
        #expect(snapshot.playlists.isEmpty)
        #expect(snapshot.unchangedPlaylistIDs == ["a"])
        #expect(snapshot.failedPlaylistIDs == ["b"])
    }

    @Test func everyFieldOfTheIndexRowCounts() {
        let base = FnMusicPlaylistIndexEntry(id: "a", name: "Harbor", trackCount: 2, coverID: "c", updatedAt: "5")
        #expect(base.fingerprint == FnMusicPlaylistIndexEntry(id: "a", name: "Harbor", trackCount: 2, coverID: "c", updatedAt: "5").fingerprint)
        let others = [
            FnMusicPlaylistIndexEntry(id: "b", name: "Harbor", trackCount: 2, coverID: "c", updatedAt: "5"),
            FnMusicPlaylistIndexEntry(id: "a", name: "Harbors", trackCount: 2, coverID: "c", updatedAt: "5"),
            FnMusicPlaylistIndexEntry(id: "a", name: "Harbor", trackCount: 3, coverID: "c", updatedAt: "5"),
            FnMusicPlaylistIndexEntry(id: "a", name: "Harbor", trackCount: nil, coverID: "c", updatedAt: "5"),
            FnMusicPlaylistIndexEntry(id: "a", name: "Harbor", trackCount: 2, coverID: nil, updatedAt: "5"),
            FnMusicPlaylistIndexEntry(id: "a", name: "Harbor", trackCount: 2, coverID: "c", updatedAt: "6"),
            FnMusicPlaylistIndexEntry(id: "a", name: "Harbor", trackCount: 2, coverID: "c", updatedAt: nil),
            FnMusicPlaylistIndexEntry(id: "a", name: "Harbor|1:2", trackCount: nil, coverID: "c", updatedAt: "5"),
        ]
        #expect(Set(others.map(\.fingerprint)).count == others.count)
        #expect(!others.map(\.fingerprint).contains(base.fingerprint))
    }

    /// 曲目数和更新时间都没有:换了歌也看不出来,每次都读。
    @Test func aRowWithNeitherCountNorTimestampIsAlwaysRead() async throws {
        #expect(FnMusicPlaylistIndexEntry(id: "a", name: "Harbor", trackCount: nil, coverID: "c", updatedAt: nil).fingerprint == nil)
        let server = Server()
        server.setIndex([Self.entry("a", count: nil, updatedAt: nil), Self.entry("b", count: nil, updatedAt: "2026-12-23T10:00:00Z")])
        let first = try await server.client.playlists()
        #expect(Set(first.indexFingerprints.keys) == ["b"], "a time written as text still counts")
        _ = server.takeRequests()
        let second = try await server.client.playlists(isUnchanged: { _, _ in true })
        #expect(second.playlists.map(\.id) == ["a"])
        #expect(second.unchangedPlaylistIDs == ["b"])
    }
}
