import Foundation
import Testing
@testable import PrimuseKit

@Suite("Songloft catalog")
struct SongloftCatalogTests {
    @Test func detectsSameCountEditsAdditionsAndReplacements() async throws {
        let fixture = SongloftCatalogStub()
        let client = fixture.client()
        let old = try await client.catalogSnapshot(books: "books")
        #expect(SongloftCatalogSnapshot(revision: old.revision) == old)
        await fixture.set(title: "Edited")
        let edited = try await client.catalogSnapshot(books: "books")
        #expect(edited.revision != old.revision)
        let rows = try await client.changedTracks(since: old, through: edited, books: "books")
        #expect(rows?.map(\.id) == [2])
        #expect(rows?.first?.title == "Edited")
        await fixture.set(title: "New", newestID: 3, count: 3)
        let added = try await client.catalogSnapshot(books: "books")
        let additions = try await client.changedTracks(since: edited, through: added, books: "books")
        #expect(additions?.map(\.id) == [3, 2])
        await fixture.set(title: "Replacement", newestID: 4, count: 3)
        let replacement = try await client.catalogSnapshot(books: "books")
        #expect(replacement.revision != added.revision)
        let requiresFullWalk = try await client.changedTracks(since: added, through: replacement, books: "books")
        #expect(requiresFullWalk == nil)
        let relabeled = try await client.catalogSnapshot(books: "other")
        #expect(relabeled.revision != replacement.revision)
        #expect(!relabeled.permitsWindow(since: replacement))
        #expect(await fixture.paths.allSatisfy { !$0.hasSuffix("/songs/ids") })
    }

    @Test func largeCatalogIsDemandDrivenAndOrderedPlaylistUsesPages() async throws {
        let fixture = SongloftCatalogStub()
        let client = fixture.client()
        await fixture.set(title: "List", newestID: 1201, count: 1201)
        var iterator = await client.catalog().makeAsyncIterator()
        #expect(try await iterator.next()?.id == 1)
        #expect(await fixture.offsets == [0])
        for _ in 1..<500 { _ = try await iterator.next() }
        #expect(await fixture.offsets == [0])
        #expect(try await iterator.next()?.id == 501)
        #expect(await fixture.offsets == [0, 500])
        let ids = (1...1201).reversed().map(Int64.init)
        let tracks = try await client.playlistTracks(ids: ids, playlistID: 42)
        #expect(tracks.map(\.externalID) == ids.map(String.init))
        #expect(await fixture.paths.filter { $0.hasSuffix("/playlists/42/songs") }.count == 3)
        #expect(await fixture.paths.allSatisfy { !$0.contains("/songs/") })
    }

    @Test func shiftedPageDoesNotReemitEarlierIDsOrPermitRemoval() throws {
        var walk = SongloftCatalogPagination()
        let decoder = SongloftAPIProtocol.decoder()
        let first = try decoder.decode(SongloftTrackPage.self, from: Data(
            #"{"songs":[{"id":10,"type":"local"},{"id":20,"type":"remote"}],"total":4,"limit":2,"offset":0}"#.utf8))
        let last = try decoder.decode(SongloftTrackPage.self, from: Data(
            #"{"songs":[{"id":20,"type":"remote"},{"id":30,"type":"local"}],"total":4,"limit":2,"offset":2}"#.utf8))
        _ = try walk.accept(first, requestedLimit: 2)
        let result = try walk.accept(last, requestedLimit: 2)
        #expect(result.tracks.map(\.id) == [30])
        #expect(walk.driftObserved)
        #expect(walk.offset == 4)
    }
}

private actor SongloftCatalogStub {
    var title = "Initial"
    var newestID = 2
    var count = 2
    var paths: [String] = []
    var offsets: [Int] = []

    func set(title: String, newestID: Int = 2, count: Int = 2) {
        self.title = title
        self.newestID = newestID
        self.count = count
    }

    nonisolated func client() -> SongloftServiceClient {
        let source = MusicSource(id: "sl", name: "Songloft", type: .songloft, host: "music.invalid")
        return SongloftServiceClient(
            source: source, credential: SourceCredential(username: "test", password: "fixture"),
            transport: SongloftRequestTransport(data: { try await self.reply($0) },
                download: { _ in throw URLError(.unsupportedURL) })
        )
    }

    private func reply(_ request: URLRequest) throws -> (Data, URLResponse) {
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
        else { throw URLError(.badURL) }
        paths.append(url.path)
        if url.path.hasSuffix("/auth/login") {
            return (Data(#"{"access_token":"token","refresh_token":"refresh","expires_in":3600}"#.utf8), response)
        }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let limit = Int(query.first { $0.name == "limit" }?.value ?? "") ?? 0
        let offset = Int(query.first { $0.name == "offset" }?.value ?? "") ?? 0
        let playlist = url.path.hasSuffix("/playlists/42/songs")
        let descending = playlist || query.contains(URLQueryItem(name: "order", value: "desc"))
        if !descending { offsets.append(offset) }
        let songs = (offset..<min(count, offset + limit)).map { index -> [String: Any] in
            let id = descending ? newestID - index : index + 1
            let time = id == 1 ? "2026-01-01T00:00:00Z" : "2026-01-02T00:00:00Z"
            return ["id": id, "type": "local", "title": title, "format": "mp3", "updated_at": time]
        }
        let json: [String: Any] = ["songs": songs, "limit": limit, "offset": offset, "total": count]
        return (try JSONSerialization.data(withJSONObject: json), response)
    }
}
