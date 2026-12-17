import Foundation
import Testing
@testable import PrimuseKit

@Suite("Songloft playlist writeback")
struct SongloftPlaylistWriteTests {
    @Test func createAndRenamePreservesServerDescriptionLabelsAndCover() async throws {
        let fixture = PlaylistFixture()
        let client = fixture.client()
        let created = try await client.createPlaylist(named: "  Road trip  ")
        #expect(created.name == "Road trip")
        #expect(created.songCount == 0)
        let renamed = try await client.updatePlaylist(id: created.id, name: "Travel", audiobook: true)
        #expect(renamed.isAudiobook)
        #expect(renamed.labels?.contains("personal") == true)
        #expect(renamed.name == "Travel")
        #expect(renamed.coverUrl == "https://example.invalid/cover.jpg")
        #expect(renamed.description == "My note")
        let edited = try await client.updatePlaylist(id: created.id, description: "Replacement")
        #expect(edited.name == "Travel")
        #expect(edited.description == "Replacement")
        #expect(edited.isAudiobook)
        let requests = await fixture.writes
        #expect(requests.map(\.httpMethod) == ["POST", "PUT", "PUT"])
        let createdBody = try body(requests[0])
        #expect((createdBody["request_id"] as? String)?.isEmpty == false)
        let update = try body(requests[1])
        #expect(Set(update.keys) == ["name", "description", "audiobook"])
        #expect(update["description"] as? String == "My note")
        #expect(try body(requests[2])["audiobook"] == nil)
    }

    @Test func staleEditorPreservesNewerUntouchedFieldsButRefusesChangedNames() async throws {
        let fixture = PlaylistFixture()
        let client = fixture.client()
        let original = try await client.editablePlaylist(id: 3)
        _ = try await client.updatePlaylist(id: 3, description: "Changed in web player")
        let updated = try await client.updatePlaylist(id: 3, name: "New", expected: original)
        #expect(updated.description == "Changed in web player")
        await #expect(throws: SongloftPlaylistWriteError.changed) {
            try await client.updatePlaylist(id: 3, name: "Stale", expected: original)
        }
        #expect(await fixture.writes.count == 2)
    }

    @Test func olderServerAcceptsRenameButNotAudiobookSwitch() async throws {
        let fixture = PlaylistFixture(.older)
        let client = fixture.client()
        #expect(try await client.updatePlaylist(id: 3, name: "New").name == "New")
        await #expect(throws: SongloftPlaylistWriteError.readOnly) {
            try await client.updatePlaylist(id: 3, audiobook: true)
        }
        #expect(await fixture.writes.count == 1)
    }

    @Test func removedSongsArePlaylistMembersOnlyAndOrderingIsConfirmed() async throws {
        let fixture = PlaylistFixture()
        let client = fixture.client()
        let removed = try await client.removeSongs([7, 900], fromPlaylist: 3)
        #expect(removed.ids == [9, 11])
        let reordered = try await client.reorderPlaylist(id: 3, expected: [9, 11], ordered: [11, 9])
        #expect(reordered.ids == [11, 9])
        let writes = await fixture.writes
        #expect(writes.map(\.httpMethod) == ["DELETE", "PUT"])
        #expect(writes.map { $0.url?.path } == ["/api/v1/playlists/3/songs/7", "/api/v1/playlists/3/songs/reorder"])
    }

    @Test func onlyReorderFreshAndCompleteMembership() async throws {
        let fixture = PlaylistFixture()
        let client = fixture.client()
        await #expect(throws: SongloftPlaylistWriteError.changed) {
            try await client.reorderPlaylist(id: 3, expected: [9, 7, 11], ordered: [11, 7, 9])
        }
        await #expect(throws: SongloftServiceError.invalidResponse) {
            try await client.reorderPlaylist(id: 3, expected: [7, 9, 11], ordered: [12, 9, 7])
        }
        #expect(await fixture.writes.isEmpty)
        let truncated = PlaylistFixture(.partial)
        await #expect(throws: SongloftServiceError.invalidResponse) {
            try await truncated.client().removeSongs([7], fromPlaylist: 3)
        }
        #expect(await truncated.writes.isEmpty)
    }

    @Test func ignoresAcknowledgementsWithoutPersistedEditsAndProtectsBuiltIns() async throws {
        let fixture = PlaylistFixture(.ignored)
        let client = fixture.client()
        await #expect(throws: SongloftPlaylistWriteError.notConfirmed) {
            try await client.removeSongs([7], fromPlaylist: 3)
        }
        await #expect(throws: SongloftPlaylistWriteError.notConfirmed) {
            try await client.reorderPlaylist(id: 3, expected: [7, 9, 11], ordered: [9, 11, 7])
        }
        await #expect(throws: SongloftPlaylistWriteError.notConfirmed) {
            try await client.updatePlaylist(id: 3, name: "Silent failure")
        }
        await #expect(throws: SongloftPlaylistWriteError.readOnly) {
            try await client.updatePlaylist(id: 1, name: "Wrong")
        }
        let malformed = PlaylistFixture(.missingName)
        await #expect(throws: SongloftServiceError.invalidResponse) {
            try await malformed.client().updatePlaylist(id: 3, description: "New note")
        }
        #expect(await malformed.writes.isEmpty)
        let builtIn = PlaylistFixture(.builtIn)
        await #expect(throws: SongloftPlaylistWriteError.readOnly) {
            try await builtIn.client().removeSongs([7], fromPlaylist: 3)
        }
        #expect(await builtIn.writes.isEmpty)
    }

    private func body(_ request: URLRequest) throws -> [String: Any] {
        let data = try #require(request.httpBody)
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}

private actor PlaylistFixture {
    enum Mode { case normal, older, ignored, partial, builtIn, missingName }
    private let mode: Mode
    private(set) var writes: [URLRequest] = []
    private var name = "Original"
    private var note = "My note"
    private var labels: [String]
    private var ids = [7, 9, 11]

    init(_ mode: Mode = .normal) {
        self.mode = mode
        self.labels = mode == .builtIn ? ["built_in"] : ["personal"]
    }

    nonisolated func client() -> SongloftServiceClient {
        let source = MusicSource(id: "test", name: "Songloft", type: .songloft, host: "example.invalid")
        let transport = SongloftRequestTransport(
            data: { try await self.reply($0) }, download: { _ in throw URLError(.unsupportedURL) }
        )
        return SongloftServiceClient(
            source: source, credential: SourceCredential(username: "test", password: "fixture"), transport: transport
        )
    }

    private func reply(_ request: URLRequest) throws -> (Data, URLResponse) {
        let url = try #require(request.url)
        let path = String(url.path.dropFirst("/api/v1".count))
        let method = request.httpMethod ?? "GET"
        func result(_ json: [String: Any], status: Int = 200) throws -> (Data, URLResponse) {
            let response = try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil))
            return (try JSONSerialization.data(withJSONObject: json), response)
        }
        if path == "/auth/login" {
            return try result(["access_token": "fixture", "refresh_token": "fixture", "expires_in": 7200])
        }
        if method != "GET" { writes.append(request) }
        let body = try JSONSerialization.jsonObject(with: request.httpBody ?? Data("{}".utf8)) as? [String: Any] ?? [:]
        switch (method, path) {
        case ("GET", "/version"):
            return try result(["version": mode == .older ? "v2.12.0" : "v2.13.15"])
        case ("POST", "/playlists"):
            name = try #require(body["name"] as? String)
            ids.removeAll()
            return try result(["id": 3], status: 201)
        case ("GET", "/playlists/3"):
            var detail: [String: Any] = [
                "id": 3, "name": name, "type": "normal", "description": note, "labels": labels, "song_count": ids.count,
                "cover_url": "https://example.invalid/cover.jpg"
            ]
            if mode == .missingName { detail.removeValue(forKey: "name") }
            return try result(detail)
        case ("GET", "/playlists/3/song-ids"):
            return try result(["ids": mode == .partial ? [7] : ids, "total": ids.count])
        case ("PUT", "/playlists/3"):
            if mode != .ignored {
                name = body["name"] as? String ?? ""
                note = body["description"] as? String ?? ""
                if let audiobook = body["audiobook"] as? Bool {
                    labels.removeAll { $0 == "audiobook" }
                    if audiobook { labels.append("audiobook") }
                }
            }
        case ("DELETE", "/playlists/3/songs/7"):
            if mode != .ignored { ids.removeAll { $0 == 7 } }
        case ("PUT", "/playlists/3/songs/reorder"):
            if mode != .ignored { ids = try #require(body["song_ids"] as? [Int]) }
        default: throw URLError(.badURL)
        }
        return try result([:])
    }
}
