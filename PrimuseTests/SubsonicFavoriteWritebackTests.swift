import CryptoKit
import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class SubsonicFavoriteWritebackTests: XCTestCase {
    func testNavidromeDocumentKeepsIndependentReadingCuesThroughOfflineCache() async throws {
        let host = "three-tracks.invalid"
        SubsonicFavoriteURLProtocol.configure(host: host, mode: .success)
        let (source, session) = makeSource(host: host)
        defer { session.invalidateAndCancel() }
        let path = "/songs/paper-score.m4a"
        let response = await source.readServerLyrics(for: path)
        guard case .document(let lines) = response else { return XCTFail("Expected structured lyrics") }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = MetadataAssetStore(storageDirectory: folder)
        let saved = await store.cacheLyrics(LyricsDocumentSource.server("Navidrome").stamped(lines), forSongID: "paper-score")
        XCTAssertTrue(saved)
        let reloaded = await MetadataAssetStore(storageDirectory: folder).cachedLyrics(forSongID: "paper-score")
        let line = try XCTUnwrap(reloaded?.first)
        XCTAssertEqual(line.text, "雾钟")
        XCTAssertEqual(line.syllables?.map(\.start), [0.2, 0.5])
        XCTAssertEqual(line.manualTranslation?.text, "Mist bell")
        XCTAssertEqual(line.romanization, "wu zhong")
        XCTAssertEqual(line.romanizationSyllables?.map(\.start), [0.22, 0.53])
        XCTAssertEqual(line.romanizationSyllables?.map(\.end), [0.51, 0.82])
        let raw = try XCTUnwrap(response.sourceText)
        XCTAssertTrue(LyricsContentParser.isTTML(raw))
        XCTAssertEqual(LyricsParser.parse(raw).first?.romanizationSyllables, line.romanizationSyllables)
        await source.disconnect()
    }

    func testZSpaceStandardSubsonicCatalogAndPlaylistsDoNotRequireOpenSubsonic() async throws {
        let host = "zspace-legacy.invalid"
        SubsonicFavoriteURLProtocol.configure(host: host, mode: .legacyCatalogue)
        let (source, session) = makeSource(host: host, type: .zspace)
        defer { session.invalidateAndCancel() }
        var songs: [Song] = []
        for try await scanned in try await source.scanSongs(from: "/") {
            songs.append(scanned.song)
        }
        XCTAssertEqual(songs.map(\.filePath), ["/songs/track.a-42.flac"])
        XCTAssertEqual(songs.first?.title, "纸灯")
        XCTAssertEqual(songs.first.map { "\($0.albumTitle ?? "")|\($0.albumVersion ?? "")" }, "夜航|豪华版")
        let playlists = try await source.fetchServerPlaylists()
        XCTAssertTrue(playlists.failedPlaylistIDs.isEmpty)
        XCTAssertEqual(playlists.playlists.first?.trackIDs, ["track.a-42"])
        let methods = SubsonicFavoriteURLProtocol.requests(host: host).compactMap(\.url?.lastPathComponent)
        XCTAssertTrue(methods.contains("getAlbumList2.view"))
        XCTAssertTrue(methods.contains("getAlbum.view"))
        XCTAssertFalse(methods.contains("search3.view"))
        await source.disconnect()
    }

    func testZSpacePlaybackRangeArtworkAndLyricsUseAuthenticatedMusicAPI() async throws {
        let host = "zspace-media.invalid"
        SubsonicFavoriteURLProtocol.configure(host: host, mode: .success)
        let (source, session) = makeSource(host: host, type: .zspace)
        defer { session.invalidateAndCancel() }
        let path = "/songs/track.a-42.flac"
        let streamValue = try await source.streamingURL(for: path)
        let stream = try XCTUnwrap(streamValue)
        let query = URLComponents(url: stream, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(stream.host, host)
        XCTAssertEqual(stream.path, "/rest/stream.view")
        XCTAssertEqual(query.first { $0.name == "id" }?.value, "track.a-42")
        XCTAssertEqual(query.first { $0.name == "format" }?.value, "raw")
        XCTAssertNotNil(query.first { $0.name == "t" }?.value)
        XCTAssertNil(query.first { $0.name == "p" })

        let bytes = try await source.fetchRange(path: path, offset: 0, length: 4)
        XCTAssertEqual(bytes, Data("fLaC".utf8))
        let rangeRequest = SubsonicFavoriteURLProtocol.requests(host: host).first { $0.url?.path == "/rest/stream.view" }
        XCTAssertEqual(rangeRequest?.value(forHTTPHeaderField: "Range"), "bytes=0-3")

        let artworkValue = try await source.imageURL(for: "subsonic-cover/cover-42")
        let artwork = try XCTUnwrap(artworkValue)
        XCTAssertEqual(artwork.host, host)
        XCTAssertEqual(artwork.path, "/rest/getCoverArt.view")
        let artworkQuery = URLComponents(url: artwork, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(artworkQuery.first { $0.name == "id" }?.value, "cover-42")
        XCTAssertNotNil(artworkQuery.first { $0.name == "t" }?.value)
        let lyrics = await source.fetchServerLyrics(for: path)
        XCTAssertTrue(lyrics?.contains("纸灯照过长街") == true)
        await source.disconnect()
    }

    func testZSpaceFavoritesRoundTripThroughMusicService() async throws {
        let host = "zspace-favorites.invalid"
        SubsonicFavoriteURLProtocol.configure(host: host, mode: .success)
        let (source, session) = makeSource(host: host, type: .zspace)
        defer { session.invalidateAndCancel() }
        let starred = try await source.setServerFavorite(itemID: "song.a-42", isFavorite: true)
        XCTAssertTrue(starred.itemIDs.contains("song.a-42"))
        let cleared = try await source.setServerFavorite(itemID: "song.a-42", isFavorite: false)
        XCTAssertFalse(cleared.itemIDs.contains("song.a-42"))
        let requests = SubsonicFavoriteURLProtocol.requests(host: host)
        XCTAssertEqual(requests.first?.url?.lastPathComponent, "ping.view")
        XCTAssertTrue(requests.contains { $0.url?.lastPathComponent == "star.view" })
        XCTAssertTrue(requests.contains { $0.url?.lastPathComponent == "unstar.view" })
    }

    func testFavoritesIncludePlayableSongsBeforeTheCatalogHasBeenScanned() async throws {
        let host = "favorite-unscanned.invalid"
        SubsonicFavoriteURLProtocol.configure(host: host, mode: .unscannedStarred)
        let (source, session) = makeSource(host: host)
        defer { session.invalidateAndCancel() }

        let snapshot = try await source.fetchServerFavorites()

        XCTAssertTrue(snapshot.isComplete)
        XCTAssertEqual(snapshot.itemIDs, ["new-song"])
        let song = try XCTUnwrap(snapshot.playableSongs["new-song"])
        XCTAssertEqual(song.sourceID, host)
        XCTAssertEqual(song.filePath, "/songs/new-song.flac")
        XCTAssertEqual(song.serverFilePath, "Archive/Disc 2/New Song.flac")
        XCTAssertEqual(song.title, "New Song")
        XCTAssertEqual(song.albumTitle, "New Album")
        XCTAssertEqual(song.artistName, "Artist")
        XCTAssertEqual(song.duration, 180)
        XCTAssertEqual(SubsonicFavoriteURLProtocol.requests(host: host).compactMap(\.url?.path),
                       ["/rest/ping.view", "/rest/getStarred2.view"])
    }

    func testMissingInternetRadioAPIIsAnUnavailableCapability() async throws {
        let host = "missing-radio-" + UUID().uuidString.lowercased() + ".invalid"
        SubsonicFavoriteURLProtocol.configure(host: host, mode: .success)
        let (source, session) = makeSource(host: host)
        defer { session.invalidateAndCancel() }
        let snapshot = try await source.fetchServerRadioStations()
        XCTAssertNil(snapshot, "Unsupported radio APIs must preserve mirrored stations without reporting a sync failure")
        XCTAssertEqual(SubsonicFavoriteURLProtocol.requests(host: host).filter {
            $0.url?.path == "/rest/getInternetRadioStations.view"
        }.count, 1)
    }

    func testStarAndUnstarUseOnlyTheOpaqueSongIDAndAreIdempotent() async throws {
        let host = "favorite-success.invalid"
        SubsonicFavoriteURLProtocol.configure(host: host, mode: .success)
        let (source, session) = makeSource(host: host)
        defer { session.invalidateAndCancel() }

        _ = try await source.setServerFavorite(itemID: "song.a-42", isFavorite: true)
        _ = try await source.setServerFavorite(itemID: "song.a-42", isFavorite: true)
        _ = try await source.setServerFavorite(itemID: "song.a-42", isFavorite: false)
        let finalSnapshot = try await source.setServerFavorite(itemID: "song.a-42", isFavorite: false)

        XCTAssertFalse(finalSnapshot.itemIDs.contains("song.a-42"))
        let mutationRequests = SubsonicFavoriteURLProtocol.requests(host: host).filter {
            $0.url?.path == "/rest/star.view" || $0.url?.path == "/rest/unstar.view"
        }
        XCTAssertEqual(mutationRequests.map { $0.url?.path }, [
            "/rest/star.view",
            "/rest/star.view",
            "/rest/unstar.view",
            "/rest/unstar.view",
        ])
        for request in mutationRequests {
            XCTAssertEqual(request.httpMethod, "GET")
            let items = URLComponents(url: try XCTUnwrap(request.url), resolvingAgainstBaseURL: false)?
                .queryItems ?? []
            let objectItems = items.filter { ["id", "albumId", "artistId"].contains($0.name) }
            XCTAssertEqual(objectItems, [URLQueryItem(name: "id", value: "song.a-42")])
        }
    }

    func testHTTPApplicationTransportAndConfirmationErrorsRemainDistinct() async throws {
        try await assertAuthenticationFailure(mode: .httpUnauthorized, host: "favorite-401.invalid")
        try await assertAuthenticationFailure(mode: .httpForbidden, host: "favorite-403.invalid")
        try await assertAuthenticationFailure(mode: .applicationAuthenticationFailure, host: "favorite-40.invalid")
        try await assertConnectionFailure(mode: .httpServerFailure, host: "favorite-500.invalid")
        try await assertConnectionFailure(mode: .applicationDataFailure, host: "favorite-70.invalid")
        try await assertConnectionFailure(mode: .confirmationMismatch, host: "favorite-mismatch.invalid")
        try await assertURLError(.timedOut, mode: .timedOut, host: "favorite-timeout.invalid")
        try await assertURLError(
            .notConnectedToInternet,
            mode: .offline,
            host: "favorite-offline.invalid"
        )
    }

    func testInvalidItemIDNeverReachesAStarOrUnstarEndpoint() async throws {
        let host = "favorite-invalid-id.invalid"
        SubsonicFavoriteURLProtocol.configure(host: host, mode: .success)
        let (source, session) = makeSource(host: host)
        defer { session.invalidateAndCancel() }

        do {
            _ = try await source.setServerFavorite(itemID: "nested/song", isFavorite: true)
            XCTFail("Expected invalid item ID to fail")
        } catch {
            guard let sourceError = error as? SourceError,
                  case .fileNotFound = sourceError else {
                return XCTFail("Unexpected error: \(type(of: error))")
            }
        }

        let mutationPaths = SubsonicFavoriteURLProtocol.requests(host: host).compactMap(\.url?.path)
            .filter { $0 == "/rest/star.view" || $0 == "/rest/unstar.view" }
        XCTAssertTrue(mutationPaths.isEmpty)
    }

    func testUnreadableStarredEntriesAreSkippedAndMarkTheSnapshotIncomplete() async throws {
        let host = "favorite-irregular.invalid"
        SubsonicFavoriteURLProtocol.configure(host: host, mode: .irregularStarred)
        let (source, session) = makeSource(host: host)
        defer { session.invalidateAndCancel() }

        let snapshot = try await source.fetchServerFavorites()
        XCTAssertEqual(snapshot.itemIDs, ["song-1", "42", "song-3"])
        XCTAssertFalse(snapshot.isComplete)
        do {
            _ = try await source.fetchServerCollectionFavorites()
            XCTFail("Album favorites with an unreadable entry must not be reconciled")
        } catch {
            guard let sourceError = error as? SourceError, case .connectionFailed = sourceError else {
                return XCTFail("Unexpected error: \(type(of: error))")
            }
        }

        SubsonicFavoriteURLProtocol.configure(host: host, mode: .success)
        let healthy = try await source.fetchServerFavorites()
        XCTAssertTrue(healthy.isComplete)
    }

    private func assertAuthenticationFailure(
        mode: SubsonicFavoriteURLProtocol.Mode,
        host: String
    ) async throws {
        SubsonicFavoriteURLProtocol.configure(host: host, mode: mode)
        let (source, session) = makeSource(host: host)
        defer { session.invalidateAndCancel() }

        do {
            _ = try await source.setServerFavorite(itemID: "song-1", isFavorite: true)
            XCTFail("Expected authentication failure")
        } catch {
            guard let sourceError = error as? SourceError,
                  case .authenticationFailed = sourceError else {
                return XCTFail("Unexpected error: \(type(of: error))")
            }
        }
    }

    private func assertConnectionFailure(
        mode: SubsonicFavoriteURLProtocol.Mode,
        host: String
    ) async throws {
        SubsonicFavoriteURLProtocol.configure(host: host, mode: mode)
        let (source, session) = makeSource(host: host)
        defer { session.invalidateAndCancel() }

        do {
            _ = try await source.setServerFavorite(itemID: "song-1", isFavorite: true)
            XCTFail("Expected connection failure")
        } catch {
            guard let sourceError = error as? SourceError,
                  case .connectionFailed = sourceError else {
                return XCTFail("Unexpected error: \(type(of: error))")
            }
        }
    }

    private func assertURLError(
        _ expectedCode: URLError.Code,
        mode: SubsonicFavoriteURLProtocol.Mode,
        host: String
    ) async throws {
        SubsonicFavoriteURLProtocol.configure(host: host, mode: mode)
        let (source, session) = makeSource(host: host)
        defer { session.invalidateAndCancel() }

        do {
            _ = try await source.setServerFavorite(itemID: "song-1", isFavorite: true)
            XCTFail("Expected URL error")
        } catch let error as URLError {
            XCTAssertEqual(error.code, expectedCode)
        } catch {
            XCTFail("Unexpected error: \(type(of: error))")
        }
    }

    private func makeSource(host: String, type: MusicSourceType = .navidrome) -> (SubsonicSource, URLSession) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SubsonicFavoriteURLProtocol.self]
        let session = URLSession(configuration: configuration)
        return (
            SubsonicSource(
                sourceID: host,
                sourceType: type,
                host: host,
                port: nil,
                useSsl: true,
                basePath: nil,
                username: "qa-user",
                password: "qa-password",
                session: session
            ),
            session
        )
    }
}

@MainActor
final class SubsonicTransportPromptIsolationTests: XCTestCase {
    func testHTTPTrustRequestsFailWithoutShowingOrSavingAPrompt() async throws {
        guard !SSLTrustStore.allowsInteractiveTrustPrompts else {
            return XCTFail("The test host must not allow interactive trust prompts")
        }
        let store = SSLTrustStore.shared
        let previousAlert = AppAlertCoordinator.shared.activeRequest
        let previousTrust = store.insecureHTTPDomains
        for _ in 0..<4 {
            let endpoint = "http://\(UUID().uuidString.lowercased()).invalid:8025"
            let approved = await store.requestInsecureHTTPTrust(domain: endpoint)
            XCTAssertFalse(approved)
            XCTAssertFalse(store.allowsInsecureHTTP(domain: endpoint))
        }
        XCTAssertEqual(AppAlertCoordinator.shared.activeRequest, previousAlert)
        XCTAssertEqual(store.insecureHTTPDomains, previousTrust)
        XCTAssertFalse(store.isAwaitingTransportDecision)
    }

    func testCertificateTrustRequestsAlsoFailWithoutShowingAPrompt() async throws {
        guard !SSLTrustStore.allowsInteractiveTrustPrompts else {
            return XCTFail("The test host must not allow interactive trust prompts")
        }
        let store = SSLTrustStore.shared
        let domain = UUID().uuidString.lowercased() + ".invalid"
        let previousAlert = AppAlertCoordinator.shared.activeRequest
        let firstUse = await store.requestTrust(domain: domain)
        let presented = await store.requestTrustForPresentedCertificate(domain: domain, certificateInfo: nil)
        let changed = await store.requestTrustForChangedCertificate(domain: domain, certificateInfo: nil)
        XCTAssertFalse(firstUse)
        XCTAssertFalse(presented)
        XCTAssertFalse(changed)
        XCTAssertFalse(store.isTrusted(domain: domain))
        XCTAssertEqual(AppAlertCoordinator.shared.activeRequest, previousAlert)
        XCTAssertFalse(store.isAwaitingTransportDecision)
    }

    func testAccidentalPublicHTTPFixtureFailsBeforeReachingTheNetwork() async throws {
        guard !SSLTrustStore.allowsInteractiveTrustPrompts else {
            return XCTFail("The test host must not allow interactive trust prompts")
        }
        let host = UUID().uuidString.lowercased() + ".invalid"
        let url = try XCTUnwrap(URL(string: "http://\(host):8025/rest/ping.view"))
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        do {
            _ = try await TrustedHTTPTransport.data(from: url, session: session)
            XCTFail("Unapproved HTTP must fail before opening a socket")
        } catch let error as TrustedHTTPTransportError {
            XCTAssertEqual(error, .permissionRequired(host: "http://\(host):8025"))
        }
        XCTAssertFalse(SSLTrustStore.shared.isAwaitingTransportDecision)
    }
}

@MainActor
final class SubsonicLegacyCatalogSafetyTests: XCTestCase {
    func testServerCappedAlbumPagesStillScanTheWholeLibrary() async throws {
        let (source, session, host) = makeSource(.cappedPages)
        defer { session.invalidateAndCancel() }
        var paths: [String] = []
        var releaseTypes: [String?] = []
        for try await scanned in try await source.scanSongs(from: "/") {
            paths.append(scanned.song.filePath)
            releaseTypes.append(scanned.song.contentMetadata?.releaseType)
        }
        XCTAssertEqual(releaseTypes, ["single", "ep; live", nil])
        XCTAssertEqual(paths, (0..<3).map { "/songs/song-\($0).flac" })
        XCTAssertEqual(SubsonicLegacyCatalogURLProtocol.offsets(host: host), [0, 2, 3])
        await source.disconnect()
    }

    func testServerCappedAlbumPagesStillProduceCompleteListeningStatistics() async throws {
        let (source, session, host) = makeSource(.cappedPages)
        defer { session.invalidateAndCancel() }
        let payload = try await source.fetchServerListeningStats()
        XCTAssertEqual(payload.tracks.count, 3)
        XCTAssertEqual(SubsonicLegacyCatalogURLProtocol.offsets(host: host), [0, 2, 3])
        await source.disconnect()
    }

    func testRepeatedFullAlbumPageStopsBeforeAnotherRequest() async throws {
        let (source, session, host) = makeSource(.repeatedFullPage)
        defer { session.invalidateAndCancel() }
        do {
            for try await _ in try await source.scanSongs(from: "/") {}
            XCTFail("Repeated pages must not complete a catalogue snapshot")
        } catch let SourceError.connectionFailed(message) {
            XCTAssertTrue(message.contains("no progress"))
        }
        XCTAssertEqual(SubsonicLegacyCatalogURLProtocol.offsets(host: host), [0, 500])
        await source.disconnect()
    }

    func testRepeatedShortAlbumPageCannotCompleteScanOrStatistics() async throws {
        for statistics in [false, true] {
            let (source, session, host) = makeSource(.repeatedShortPage)
            defer { session.invalidateAndCancel() }
            do {
                if statistics {
                    _ = try await source.fetchServerListeningStats()
                } else {
                    for try await _ in try await source.scanSongs(from: "/") {}
                }
                XCTFail("Repeated pages must not publish a complete snapshot")
            } catch {
                XCTAssertEqual(SubsonicLegacyCatalogURLProtocol.offsets(host: host), [0, 2])
            }
            await source.disconnect()
        }
    }

    func testIncompleteAlbumsCannotCompleteScanOrStatistics() async throws {
        for mode: SubsonicLegacyCatalogURLProtocol.Mode in [
            .missingSongs, .truncatedSongs, .wrongAlbum, .duplicateSongs, .missingPayload,
        ] {
            for statistics in [false, true] {
                let (source, session, _) = makeSource(mode)
                defer { session.invalidateAndCancel() }
                do {
                    if statistics {
                        _ = try await source.fetchServerListeningStats()
                    } else {
                        for try await _ in try await source.scanSongs(from: "/") {}
                    }
                    XCTFail("Invalid album must fail: \(mode), statistics: \(statistics)")
                } catch let SourceError.connectionFailed(message) {
                    XCTAssertTrue(message.contains("getAlbum"))
                }
                await source.disconnect()
            }
        }
    }

    func testExplicitlyEmptyAlbumsRemainValid() async throws {
        let (source, session, host) = makeSource(.emptyAlbum)
        defer { session.invalidateAndCancel() }
        var count = 0
        for try await _ in try await source.scanSongs(from: "/") { count += 1 }
        XCTAssertEqual(count, 0)
        XCTAssertEqual(SubsonicLegacyCatalogURLProtocol.offsets(host: host), [0, 1])
        await source.disconnect()
    }

    func testLaterAlbumPageFailureDoesNotCompleteAPartialScan() async throws {
        let (source, session, host) = makeSource(.laterPageFailure)
        defer { session.invalidateAndCancel() }
        var count = 0
        do {
            for try await _ in try await source.scanSongs(from: "/") { count += 1 }
            XCTFail("A failed page must not complete a partial scan")
        } catch let SourceError.connectionFailed(message) {
            XCTAssertTrue(message.contains("catalogue unavailable"))
        }
        XCTAssertEqual(count, 2)
        XCTAssertEqual(SubsonicLegacyCatalogURLProtocol.offsets(host: host), [0, 2])
        await source.disconnect()
    }

    private func makeSource(_ mode: SubsonicLegacyCatalogURLProtocol.Mode) -> (SubsonicSource, URLSession, String) {
        let host = UUID().uuidString.lowercased() + ".invalid"
        SubsonicLegacyCatalogURLProtocol.configure(host: host, mode: mode)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SubsonicLegacyCatalogURLProtocol.self]
        let session = URLSession(configuration: configuration)
        return (SubsonicSource(
            sourceID: host, sourceType: .zspace, host: host, port: 8025,
            useSsl: true, basePath: "/music", username: "qa-user",
            password: "qa-password", session: session
        ), session, host)
    }
}

private final class SubsonicLegacyCatalogURLProtocol: URLProtocol, @unchecked Sendable {
    enum Mode {
        case cappedPages, repeatedFullPage, repeatedShortPage, laterPageFailure
        case missingSongs, truncatedSongs, wrongAlbum, duplicateSongs, missingPayload, emptyAlbum
    }
    private struct State {
        let mode: Mode
        var offsets: [Int] = []
    }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var states: [String: State] = [:]

    static func configure(host: String, mode: Mode) {
        lock.lock()
        defer { lock.unlock() }
        states[host] = State(mode: mode)
    }

    static func offsets(host: String) -> [Int] {
        lock.lock()
        defer { lock.unlock() }
        return states[host]?.offsets ?? []
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let host = url.host,
              url.path.hasPrefix("/music/rest/") else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let offset = Int(query.first { $0.name == "offset" }?.value ?? "0") ?? 0
        Self.lock.lock()
        guard var state = Self.states[host] else {
            Self.lock.unlock()
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        if url.lastPathComponent == "getAlbumList2.view" { state.offsets.append(offset) }
        Self.states[host] = state
        Self.lock.unlock()

        var payload: [String: Any] = ["status": "ok", "version": "1.16.1"]
        switch url.lastPathComponent {
        case "ping.view": break
        case "getAlbumList2.view":
            // The request ceiling keeps a broken no-progress loop bounded in
            // the test; a correct client rejects the second repeated page.
            if state.offsets.count > 3 || (state.mode == .laterPageFailure && offset > 0) {
                payload = ["status": "failed", "error": ["code": 0, "message": "catalogue unavailable"]]
                break
            }
            let indices: [Int]
            switch state.mode {
            case .cappedPages:
                indices = Array(min(offset, 3)..<min(offset + 2, 3))
            case .repeatedFullPage: indices = Array(0..<500)
            case .repeatedShortPage, .laterPageFailure: indices = [0, 1]
            default: indices = offset == 0 ? [0] : []
            }
            payload["albumList2"] = ["album": indices.map { index -> [String: Any] in
                var row: [String: Any] = ["id": "album-\(index)", "name": "纸灯 \(index)"]
                if index < 2 { row["releaseTypes"] = [index == 0 ? "single" : "album"] }
                return row
            }]
        case "getAlbum.view":
            let id = query.first { $0.name == "id" }?.value ?? ""
            let songID = id.replacingOccurrences(of: "album-", with: "song-")
            let song: [String: Any] = [
                "id": songID, "title": "纸灯", "suffix": "flac", "playCount": 2,
                "duration": 180, "albumId": id,
            ]
            var album: [String: Any] = ["id": id, "songCount": 1, "song": [song]]
            if id == "album-1" { album["releaseTypes"] = [" ep ", "live"] }
            switch state.mode {
            case .missingSongs: album.removeValue(forKey: "song")
            case .truncatedSongs: album["songCount"] = 2
            case .wrongAlbum: album["id"] = "another-album"
            case .duplicateSongs: album["songCount"] = 2; album["song"] = [song, song]
            case .missingPayload: album = [:]
            case .emptyAlbum, .repeatedFullPage: album = ["id": id, "songCount": 0]
            default: break
            }
            payload["album"] = album
        default:
            payload = ["status": "failed", "error": ["code": 0, "message": "Unknown method"]]
        }
        let data = try! JSONSerialization.data(withJSONObject: ["subsonic-response": payload])
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}

private final class SubsonicFavoriteURLProtocol: URLProtocol, @unchecked Sendable {
    enum Mode: Equatable {
        case success
        case httpForbidden
        case httpUnauthorized
        case httpServerFailure
        case applicationAuthenticationFailure
        case applicationDataFailure
        case timedOut
        case offline
        case confirmationMismatch
        case irregularStarred
        case unscannedStarred
        case legacyCatalogue
    }

    private struct State {
        var mode: Mode
        var requests: [URLRequest] = []
        var starredItemIDs = Set<String>()
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var states: [String: State] = [:]

    static func configure(host: String, mode: Mode) {
        lock.lock()
        states[host] = State(mode: mode)
        lock.unlock()
    }

    static func requests(host: String) -> [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return states[host]?.requests ?? []
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host else {
            fail(.badURL)
            return
        }

        Self.lock.lock()
        guard var state = Self.states[host] else {
            Self.lock.unlock()
            fail(.cannotFindHost)
            return
        }
        state.requests.append(request)
        Self.states[host] = state
        Self.lock.unlock()

        switch url.path {
        case "/rest/getAlbumList2.view":
            let offset = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                .first { $0.name == "offset" }?.value ?? "0"
            respond(json: offset == "0"
                ? #"{"subsonic-response":{"status":"ok","albumList2":{"album":[{"id":"album-42","name":"夜航","artist":"微光"}]}}}"#
                : #"{"subsonic-response":{"status":"ok","albumList2":{}}}"#)
        case "/rest/getAlbum.view":
            respond(json: #"{"subsonic-response":{"status":"ok","album":{"id":"album-42","name":"夜航","version":"豪华版","song":[{"id":"track.a-42","title":"纸灯","album":"夜航","artist":"微光","suffix":"flac","duration":180,"size":100,"coverArt":"cover-42"}]}}}"#)
        case "/rest/getPlaylists.view":
            respond(json: #"{"subsonic-response":{"status":"ok","playlists":{"playlist":[{"id":"list-42","name":"夜航歌单","owner":"qa-user","songCount":1}]}}}"#)
        case "/rest/getPlaylist.view":
            respond(json: #"{"subsonic-response":{"status":"ok","playlist":{"id":"list-42","name":"夜航歌单","owner":"qa-user","entry":[{"id":"track.a-42","title":"纸灯","suffix":"flac"}]}}}"#)
        case "/rest/stream.view":
            let data = Data("fLaC".utf8)
            let response = HTTPURLResponse(url: url, statusCode: 206, httpVersion: "HTTP/1.1", headerFields: [
                "Content-Type": "audio/flac", "Content-Range": "bytes 0-3/100", "Content-Length": "4"
            ])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        case "/rest/getLyricsBySongId.view" where URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.contains(URLQueryItem(name: "id", value: "paper-score")) == true:
            respond(json: #"""
            {"subsonic-response":{"status":"ok","lyricsList":{"structuredLyrics":[
              {"kind":"main","lang":"zh","synced":true,"line":[{"start":200,"value":"雾钟"}],
               "cueLine":[{"index":0,"start":200,"end":900,"value":"雾钟","cue":[
                 {"start":200,"end":500,"value":"雾"},{"start":500,"end":900,"value":"钟"}]}]},
              {"kind":"translation","lang":"en","synced":true,"line":[{"start":200,"value":"Mist bell"}]},
              {"kind":"pronunciation","lang":"zh-latn","synced":true,"line":[{"start":220,"value":"wu zhong"}],
               "cueLine":[{"index":0,"start":220,"end":820,"value":"wu zhong","cue":[
                 {"start":220,"end":510,"value":"wu "},{"start":530,"end":820,"value":"zhong"}]}]}
            ]}}}
            """#)
        case "/rest/getLyricsBySongId.view":
            respond(json: #"{"subsonic-response":{"status":"ok","lyricsList":{"structuredLyrics":[{"lang":"zho","synced":true,"line":[{"start":1000,"value":"纸灯照过长街"}]}]}}}"#)
        case "/rest/getInternetRadioStations.view":
            respond(statusCode: 404, json: "{}")
        case "/rest/ping.view":
            if state.mode == .legacyCatalogue {
                respond(json: #"{"subsonic-response":{"status":"ok","version":"1.16.1"}}"#)
            } else {
                respond(json: #"{"subsonic-response":{"status":"ok","type":"navidrome","openSubsonic":true}}"#)
            }
        case "/rest/star.view", "/rest/unstar.view":
            handleMutation(host: host, url: url, state: state)
        case "/rest/getStarred2.view" where state.mode == .irregularStarred:
            // 第二首 id 是数字、第三首年份写成字符串都还认得出；缺 id 的那首和坏专辑只丢它们自己。
            respond(json: #"{"subsonic-response":{"status":"ok","starred2":{"song":[{"id":"song-1"},{"id":42},{"id":"song-3","year":"2003"},{"title":"no id"}],"album":[{"id":"album-1","name":"A"},{"name":"no id"}]}}}"#)
        case "/rest/getStarred2.view" where state.mode == .unscannedStarred:
            respond(json: #"{"subsonic-response":{"status":"ok","starred2":{"song":[{"id":"new-song","title":"New Song","artist":"Artist","album":"New Album","duration":180,"suffix":"flac","path":"Archive/Disc 2/New Song.flac"}]}}}"#)
        case "/rest/getStarred2.view":
            respondWithStarredSnapshot(host: host)
        default:
            fail(.unsupportedURL)
        }
    }

    override func stopLoading() {}

    private func handleMutation(host: String, url: URL, state: State) {
        switch state.mode {
        case .httpForbidden:
            respond(statusCode: 403, json: "{}")
        case .httpUnauthorized:
            respond(statusCode: 401, json: "{}")
        case .httpServerFailure:
            respond(statusCode: 500, json: "{}")
        case .applicationAuthenticationFailure:
            respond(json: failedResponse(code: 40, message: "Wrong credentials"))
        case .applicationDataFailure:
            respond(json: failedResponse(code: 70, message: "Song not found"))
        case .timedOut:
            fail(.timedOut)
        case .offline:
            fail(.notConnectedToInternet)
        case .success, .confirmationMismatch, .irregularStarred, .unscannedStarred, .legacyCatalogue:
            if state.mode == .success,
               let itemID = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "id" })?.value {
                Self.lock.lock()
                if var current = Self.states[host] {
                    if url.path == "/rest/star.view" {
                        current.starredItemIDs.insert(itemID)
                    } else {
                        current.starredItemIDs.remove(itemID)
                    }
                    Self.states[host] = current
                }
                Self.lock.unlock()
            }
            respond(json: #"{"subsonic-response":{"status":"ok"}}"#)
        }
    }

    private func respondWithStarredSnapshot(host: String) {
        Self.lock.lock()
        let ids = Self.states[host]?.starredItemIDs.sorted() ?? []
        Self.lock.unlock()
        let songs = ids.map { ["id": $0] }
        let root: [String: Any] = [
            "subsonic-response": [
                "status": "ok",
                "starred2": ["song": songs],
            ],
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: root),
              let json = String(data: data, encoding: .utf8) else {
            fail(.cannotDecodeContentData)
            return
        }
        respond(json: json)
    }

    private func failedResponse(code: Int, message: String) -> String {
        #"{"subsonic-response":{"status":"failed","error":{"code":\#(code),"message":"\#(message)"}}}"#
    }

    private func respond(statusCode: Int = 200, json: String) {
        guard let url = request.url,
              let response = HTTPURLResponse(
                url: url,
                statusCode: statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
              ) else {
            fail(.badServerResponse)
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(json.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    private func fail(_ code: URLError.Code) {
        client?.urlProtocol(self, didFailWithError: URLError(code))
    }
}

@MainActor
final class SubsonicServerScanTests: XCTestCase {
    func testAutomaticCatalogResourceGatePreservesExplicitUserRefresh() {
        XCTAssertFalse(ScanService.shouldDeferAutomaticServerCatalogWork(
            context: .userInitiatedForeground,
            resourcesAllowWork: false
        ))
        XCTAssertTrue(ScanService.shouldDeferAutomaticServerCatalogWork(
            context: .foregroundResume,
            resourcesAllowWork: false
        ))
        XCTAssertTrue(ScanService.shouldDeferAutomaticServerCatalogWork(
            context: .background,
            resourcesAllowWork: false
        ))
        XCTAssertFalse(ScanService.shouldDeferAutomaticServerCatalogWork(
            context: .foregroundResume,
            resourcesAllowWork: true
        ))
        XCTAssertTrue(ScanService.requiresAutomaticServerCatalogResourceGate(.navidrome))
        XCTAssertTrue(ScanService.requiresAutomaticServerCatalogResourceGate(.upnp))
        XCTAssertTrue(ScanService.requiresAutomaticServerCatalogResourceGate(.synology))
        XCTAssertFalse(ScanService.requiresAutomaticServerCatalogResourceGate(.baiduPan))
    }

    func testScanScopeChangesForCredentialOnlySourceRevision() {
        var source = MusicSource(
            id: "scope-revision",
            name: "Navidrome",
            type: .navidrome,
            host: "music.example.com",
            username: "user"
        )
        source.modifiedAt = Date(timeIntervalSinceReferenceDate: 100)
        let publicIdentity = MusicSourceScopeFingerprint.make(
            for: source,
            directories: ["/"]
        )
        let first = ScanService.scopeFingerprint(for: source, directories: ["/"])

        source.modifiedAt = Date(timeIntervalSinceReferenceDate: 101)

        XCTAssertEqual(
            publicIdentity,
            MusicSourceScopeFingerprint.make(for: source, directories: ["/"])
        )
        XCTAssertNotEqual(
            first,
            ScanService.scopeFingerprint(for: source, directories: ["/"])
        )
    }

    func testScanScopeSurvivesSourcesJSONDateRoundTrip() throws {
        var source = MusicSource(
            id: "scope-round-trip",
            name: "Navidrome",
            type: .navidrome,
            host: "music.example.com",
            username: "user"
        )
        source.modifiedAt = Date(timeIntervalSince1970: 1_788_200_000.875)
        let before = ScanService.scopeFingerprint(for: source, directories: ["/"])

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(MusicSource.self, from: encoder.encode(source))

        XCTAssertEqual(
            before,
            ScanService.scopeFingerprint(for: decoded, directories: ["/"])
        )
    }

    func testScanScopeKeepsLegacySecurityRevisionRepresentation() throws {
        var source = MusicSource(
            id: "scope-security-revision-\(UUID().uuidString)",
            name: "Navidrome",
            type: .navidrome,
            host: "music.example.com",
            username: "user"
        )
        source.modifiedAt = Date(timeIntervalSince1970: 1_788_200_000)
        let identity = MusicSourceScopeFingerprint.make(
            for: source,
            directories: ["/"]
        )
        let revision = try XCTUnwrap(
            MusicSourceSecurityRevision.revision(for: source.id)
        )
        let sourceRevision = Int64(source.modifiedAt.timeIntervalSince1970)
        let legacyValue = "\(identity)\u{1E}\(sourceRevision)\u{1E}Optional(\(revision))"
        let expected = SHA256.hash(data: Data(legacyValue.utf8))
            .map { String(format: "%02x", $0) }
            .joined()

        XCTAssertEqual(
            ScanService.scopeFingerprint(for: source, directories: ["/"]),
            expected
        )
    }

    func testSuccessfulRequestReturnsScanStatusAndUsesStartScanEndpoint() async throws {
        let host = "server-scan-success.invalid"
        SubsonicServerScanURLProtocol.configure(host: host, mode: .success)
        let (source, session) = makeSource(host: host)
        defer { Task { await source.disconnect(); session.invalidateAndCancel() } }

        let result = try await source.requestServerCatalogScan()
        guard case .accepted(let status) = result else {
            return XCTFail("Expected accepted result, got \(result)")
        }
        XCTAssertTrue(status.isScanning)
        XCTAssertEqual(status.itemCount, 42)
        XCTAssertEqual(
            status.lastCompletedScanAt,
            ISO8601DateFormatter().date(from: "2026-08-31T04:00:00Z")
        )
        let requests = SubsonicServerScanURLProtocol.requests(host: host)
        XCTAssertEqual(requests.compactMap(\.url?.path), [
            "/rest/ping.view",
            "/rest/startScan.view",
        ])
        XCTAssertEqual(requests.last?.httpMethod, "GET")
        XCTAssertEqual(
            requests.last?.url.flatMap {
                URLComponents(url: $0, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "fullScan" })?.value
            },
            "true"
        )
    }

    func testPermissionFailuresAreCapabilityResults() async throws {
        for (host, mode) in [
            ("server-scan-code50.invalid", SubsonicServerScanURLProtocol.Mode.applicationPermissionDenied),
            ("server-scan-403.invalid", .httpStatus(403)),
        ] {
            SubsonicServerScanURLProtocol.configure(host: host, mode: mode)
            let (source, session) = makeSource(host: host)
            defer { Task { await source.disconnect(); session.invalidateAndCancel() } }
            let result = try await source.requestServerCatalogScan()
            XCTAssertEqual(result, .permissionDenied)
        }
    }

    func testUnsupportedEndpointsAreCapabilityResults() async throws {
        let cases: [(String, SubsonicServerScanURLProtocol.Mode)] = [
            ("server-scan-404.invalid", .httpStatus(404)),
            ("server-scan-405.invalid", .httpStatus(405)),
            ("server-scan-410.invalid", .httpStatus(410)),
            ("server-scan-501.invalid", .httpStatus(501)),
            ("server-scan-unknown.invalid", .applicationUnsupported),
        ]
        for (host, mode) in cases {
            SubsonicServerScanURLProtocol.configure(host: host, mode: mode)
            let (source, session) = makeSource(host: host)
            defer { Task { await source.disconnect(); session.invalidateAndCancel() } }
            let result = try await source.requestServerCatalogScan()
            XCTAssertEqual(result, .unsupported)
        }
    }

    func testCredentialFailuresRemainAuthenticationFailures() async throws {
        for (host, mode) in [
            ("server-scan-401.invalid", SubsonicServerScanURLProtocol.Mode.httpStatus(401)),
            ("server-scan-code40.invalid", .applicationAuthenticationFailure),
        ] {
            SubsonicServerScanURLProtocol.configure(host: host, mode: mode)
            let (source, session) = makeSource(host: host)
            defer { Task { await source.disconnect(); session.invalidateAndCancel() } }
            do {
                _ = try await source.requestServerCatalogScan()
                XCTFail("Expected authentication failure")
            } catch let sourceError as SourceError {
                guard case .authenticationFailed = sourceError else {
                    return XCTFail("Unexpected source error: \(sourceError)")
                }
            }
        }
    }

    func testTransportFailuresRemainRetryableErrors() async throws {
        let cases: [(String, SubsonicServerScanURLProtocol.Mode)] = [
            ("server-scan-500.invalid", .httpStatus(500)),
            ("server-scan-timeout.invalid", .urlError(.timedOut)),
            ("server-scan-offline.invalid", .urlError(.notConnectedToInternet)),
        ]
        for (host, mode) in cases {
            SubsonicServerScanURLProtocol.configure(host: host, mode: mode)
            let (source, session) = makeSource(host: host)
            defer { Task { await source.disconnect(); session.invalidateAndCancel() } }
            do {
                _ = try await source.requestServerCatalogScan()
                XCTFail("Expected transport failure")
            } catch let sourceError as SourceError {
                if case .authenticationFailed = sourceError {
                    XCTFail("Transport failure was misclassified as authentication")
                }
            } catch {
                // Any non-authentication transport error preserves retry semantics.
            }
        }
    }

    func testUnsupportedDirectCatalogKeepsLegacyFallbackWithoutRetry() async throws {
        for status in [404, 405, 410, 501] {
            let host = UUID().uuidString.lowercased() + ".invalid"
            SubsonicServerScanURLProtocol.configure(host: host, mode: .httpStatus(status))
            let (source, session) = makeSource(host: host)
            defer { Task { await source.disconnect(); session.invalidateAndCancel() } }
            do { _ = try await source.songCatalogPage(from: "/", offset: 0); XCTFail("Expected capability fallback") }
            catch PagedSongCatalogError.unavailable { }
            catch { XCTFail("Lost compatibility classification: \(error)") }
            XCTAssertEqual(SubsonicServerScanURLProtocol.requests(host: host).filter { $0.url?.path == "/rest/search3.view" }.count, 1)
        }
    }

    func testPagedCatalogFetchesBoundedSearchWindows() async throws {
        let host = "server-paged-catalog.invalid"
        SubsonicServerScanURLProtocol.configure(host: host, mode: .pagedCatalog)
        let (source, session) = makeSource(host: host)
        defer { Task { await source.disconnect(); session.invalidateAndCancel() } }

        let revision = try await source.stableSongCatalogRevision()
        XCTAssertEqual(revision, "2026-08-31T04:00:00Z|501")
        let first = try await source.songCatalogPage(from: "/", offset: 0)
        XCTAssertEqual(first.itemIDs.count, 500)
        XCTAssertEqual(first.songs.count, 500)
        XCTAssertEqual(first.itemIDs.first, "song-0")
        XCTAssertEqual(first.nextOffset, 500)

        let final = try await source.songCatalogPage(from: "/", offset: 500)
        XCTAssertEqual(final.itemIDs, ["song-500"])
        XCTAssertEqual(final.songs.map(\.song.filePath), ["/songs/song-500.mp3"])
        XCTAssertEqual(final.songs.map(\.song.serverPlayCount), [500])
        XCTAssertEqual(final.nextOffset, 501)
        let end = try await source.songCatalogPage(from: "/", offset: 501)
        XCTAssertTrue(end.itemIDs.isEmpty)
        XCTAssertNil(end.nextOffset)

        let offsets: [String] = SubsonicServerScanURLProtocol.requests(host: host).compactMap { request -> String? in
            guard let url = request.url, url.path == "/rest/search3.view" else { return nil }
            return URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?
                .first(where: { $0.name == "songOffset" })?
                .value
        }
        XCTAssertEqual(offsets, ["0", "500", "501"])
        let sizes = SubsonicServerScanURLProtocol.requests(host: host).compactMap { request in
            guard let url = request.url, url.path == "/rest/search3.view" else { return nil as String? }
            return URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                .first { $0.name == "songCount" }?.value
        }
        XCTAssertEqual(sizes.filter { $0 != "0" }, ["2000", "2000", "2000"])
    }

    func testZSpacePaginatesWithStandardSubsonicPageSize() async throws {
        let host = "zspace-paged.invalid"
        SubsonicServerScanURLProtocol.configure(host: host, mode: .pagedCatalog, serverType: "contract-fixture")
        let (source, session) = makeSource(host: host, type: .zspace)
        defer { session.invalidateAndCancel() }
        _ = try await source.stableSongCatalogRevision()
        let first = try await source.songCatalogPage(from: "/", offset: 0)
        let last = try await source.songCatalogPage(from: "/", offset: 500)
        let end = try await source.songCatalogPage(from: "/", offset: 501)
        XCTAssertEqual(first.itemIDs.count, 500)
        XCTAssertEqual(first.nextOffset, 500)
        XCTAssertEqual(last.itemIDs, ["song-500"])
        XCTAssertEqual(last.songs.first?.song.filePath, "/songs/song-500.mp3")
        XCTAssertTrue(end.itemIDs.isEmpty)
        XCTAssertNil(end.nextOffset)
        let sizes = SubsonicServerScanURLProtocol.requests(host: host).compactMap { request -> String? in
            guard request.url?.lastPathComponent == "search3.view" else { return nil }
            return URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?
                .first { $0.name == "songCount" }?.value
        }
        XCTAssertEqual(sizes.filter { $0 != "0" }, ["500", "500", "500"])
        await source.disconnect()
    }

    func testPagedCatalogHonorsLegacyCheckpointWidth() async throws {
        let host = "server-paged-resume.invalid"
        SubsonicServerScanURLProtocol.configure(host: host, mode: .pagedCatalog)
        let (source, session) = makeSource(host: host)
        defer { Task { await source.disconnect(); session.invalidateAndCancel() } }
        let preferred = try await source.preferredSongCatalogPageSize()
        XCTAssertEqual(preferred, 2_000)
        _ = try await source.songCatalogPage(from: "/", offset: 0, pageSize: 500)
        let request = try XCTUnwrap(SubsonicServerScanURLProtocol.requests(host: host).last {
            $0.url?.path == "/rest/search3.view" && URLComponents(url: $0.url!, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "songCount" }?.value != "0"
        })
        XCTAssertEqual(URLComponents(url: try XCTUnwrap(request.url), resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == "songCount" }?.value, "500")
    }

    func testNavidromeLargePagesCoverEverySong() async throws {
        let host = "server-wide-pages.invalid"
        SubsonicServerScanURLProtocol.configure(host: host, mode: .widePagedCatalog)
        let (source, session) = makeSource(host: host)
        defer { Task { await source.disconnect(); session.invalidateAndCancel() } }
        var offset = 0
        var ids: [String] = []
        var sizes: [Int] = []
        while true {
            let page = try await source.songCatalogPage(from: "/", offset: offset)
            sizes.append(page.itemIDs.count)
            ids += page.itemIDs
            guard let next = page.nextOffset else { break }
            offset = next
            XCTAssertLessThan(sizes.count, 5)
        }
        XCTAssertEqual(sizes, [2_000, 2_000, 501, 0])
        XCTAssertEqual(ids, (0..<4_501).map { "song-\($0)" })
    }

    func testRepeatedShortPagesCannotLoopForever() async throws {
        let host = "server-repeated-short-page.invalid"
        SubsonicServerScanURLProtocol.configure(host: host, mode: .repeatedCatalog)
        let (source, session) = makeSource(host: host)
        defer { Task { await source.disconnect(); session.invalidateAndCancel() } }
        do {
            for try await _ in try await source.scanSongs(from: "/") {}
            XCTFail("A server ignoring offsets cannot finish an authoritative scan")
        } catch SourceError.connectionFailed(let message) {
            XCTAssertTrue(message.contains("changed repeatedly"))
        }
        let calls = SubsonicServerScanURLProtocol.requests(host: host).filter { $0.url?.path == "/rest/search3.view" }.count
        XCTAssertGreaterThanOrEqual(calls, 5)
        XCTAssertLessThanOrEqual(calls, 12)
    }

    func testTimedOutWidePagesRecoverWithoutChangingCheckpointBoundaries() async throws {
        let host = "server-wide-timeout.invalid"
        SubsonicServerScanURLProtocol.configure(host: host, mode: .widePageTimeout)
        let (source, session) = makeSource(host: host)
        defer { Task { await source.disconnect(); session.invalidateAndCancel() } }
        var offset = 0
        var ids: [String] = []
        var sizes: [Int] = []
        while true {
            let page = try await source.songCatalogPage(from: "/", offset: offset, pageSize: 2_000)
            sizes.append(page.itemIDs.count)
            ids += page.itemIDs
            guard let next = page.nextOffset else { break }
            offset = next
            XCTAssertLessThan(sizes.count, 5)
        }
        XCTAssertEqual(sizes, [2_000, 2_000, 501, 0])
        XCTAssertEqual(ids, (0..<4_501).map { "song-\($0)" })
        let repeatedFirst = try await source.songCatalogPage(from: "/", offset: 0, pageSize: 2_000)
        XCTAssertEqual(repeatedFirst.itemIDs, Array(ids.prefix(2_000)))
        let widths = songRequestWidths(host: host)
        XCTAssertEqual(widths.first, 2_000)
        XCTAssertEqual(widths.filter { $0 == 2_000 }.count, 1)
        XCTAssertTrue(widths.dropFirst().allSatisfy { $0 <= 500 })
    }

    func testSongPageFallbackIsBoundedAndDoesNotRetryCancellationOrConnectivityFailures() async throws {
        for code in [URLError.timedOut, .cancelled, .notConnectedToInternet] {
            let host = "server-page-failure-\(code.rawValue).invalid"
            SubsonicServerScanURLProtocol.configure(host: host, mode: .songPageFailure(code))
            let (source, session) = makeSource(host: host)
            defer { Task { await source.disconnect(); session.invalidateAndCancel() } }
            do {
                _ = try await source.songCatalogPage(from: "/", offset: 0, pageSize: 2_000)
                XCTFail("Expected the page failure to remain visible")
            } catch let error as URLError {
                XCTAssertEqual(error.code, code)
            }
            XCTAssertEqual(songRequestWidths(host: host), code == .timedOut ? [2_000, 500] : [2_000])
        }
    }

    private func songRequestWidths(host: String) -> [Int] {
        SubsonicServerScanURLProtocol.requests(host: host).compactMap { request in
            guard let url = request.url, url.lastPathComponent == "search3.view" else { return nil }
            let width = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                .first { $0.name == "songCount" }?.value.flatMap(Int.init)
            return width.flatMap { $0 > 0 ? $0 : nil }
        }
    }

    func testFailedServerScanCannotAuthorizeCatalogSnapshot() async throws {
        let host = "server-failed-scan.invalid"
        SubsonicServerScanURLProtocol.configure(host: host, mode: .failedScanStatus)
        let (source, session) = makeSource(host: host)
        defer { Task { await source.disconnect(); session.invalidateAndCancel() } }

        do {
            _ = try await source.stableSongCatalogRevision()
            XCTFail("Expected failed server scan to reject the catalogue snapshot")
        } catch let sourceError as SourceError {
            guard case .connectionFailed(let detail) = sourceError else {
                return XCTFail("Unexpected source error: \(sourceError)")
            }
            XCTAssertTrue(detail.contains("scanner stopped"))
        }
    }

    private func makeSource(host: String, type: MusicSourceType = .navidrome) -> (SubsonicSource, URLSession) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SubsonicServerScanURLProtocol.self]
        let session = URLSession(configuration: configuration)
        return (
            SubsonicSource(
                sourceID: host,
                sourceType: type,
                host: host,
                port: nil,
                useSsl: true,
                basePath: nil,
                username: "qa-user",
                password: "qa-password",
                session: session
            ),
            session
        )
    }
}

private final class SubsonicServerScanURLProtocol: URLProtocol, @unchecked Sendable {
    enum Mode: Equatable {
        case success
        case applicationPermissionDenied
        case applicationAuthenticationFailure
        case applicationUnsupported
        case pagedCatalog
        case widePagedCatalog
        case widePageTimeout
        case songPageFailure(URLError.Code)
        case repeatedCatalog
        case failedScanStatus
        case httpStatus(Int)
        case urlError(URLError.Code)
    }

    private struct State {
        var mode: Mode
        var serverType: String
        var requests: [URLRequest] = []
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var states: [String: State] = [:]

    static func configure(host: String, mode: Mode, serverType: String = "navidrome") {
        lock.lock()
        states[host] = State(mode: mode, serverType: serverType)
        lock.unlock()
    }

    static func requests(host: String) -> [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return states[host]?.requests ?? []
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host else {
            fail(.badURL)
            return
        }
        Self.lock.lock()
        guard var state = Self.states[host] else {
            Self.lock.unlock()
            fail(.cannotFindHost)
            return
        }
        state.requests.append(request)
        Self.states[host] = state
        Self.lock.unlock()

        if url.path == "/rest/ping.view" {
            respond(json: #"{"subsonic-response":{"status":"ok","type":"\#(state.serverType)","openSubsonic":true}}"#)
            return
        }
        if url.path == "/rest/getMusicFolders.view" {
            respond(json: #"{"subsonic-response":{"status":"ok","musicFolders":{"musicFolder":[{"id":1,"name":"Music"}]}}}"#)
            return
        }
        if url.path == "/rest/getScanStatus.view" {
            switch state.mode {
            case .pagedCatalog, .widePagedCatalog, .widePageTimeout, .songPageFailure, .repeatedCatalog:
                respond(json: #"{"subsonic-response":{"status":"ok","scanStatus":{"scanning":false,"count":501,"lastScan":"2026-08-31T04:00:00Z"}}}"#)
                return
            case .failedScanStatus:
                respond(json: #"{"subsonic-response":{"status":"ok","scanStatus":{"scanning":false,"count":500,"lastScan":"2026-08-31T04:00:00Z","error":"scanner stopped after an I/O failure"}}}"#)
                return
            default:
                break
            }
        }
        if url.path == "/rest/search3.view", case .httpStatus(let status) = state.mode {
            respond(statusCode: status, json: "{}")
            return
        }
        if url.path == "/rest/search3.view", case .songPageFailure(let code) = state.mode {
            fail(code)
            return
        }
        if url.path == "/rest/search3.view", [.pagedCatalog, .widePagedCatalog, .widePageTimeout, .repeatedCatalog].contains(state.mode) {
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
            let offset = items?
                .first(where: { $0.name == "songOffset" })?
                .value
                .flatMap(Int.init) ?? 0
            let requested = items?.first { $0.name == "songCount" }?.value.flatMap(Int.init) ?? 500
            if requested == 0 {
                respond(json: #"{"subsonic-response":{"status":"ok","searchResult3":{"album":[]}}}"#)
                return
            }
            if state.mode == .widePageTimeout, requested > 500 {
                fail(.timedOut)
                return
            }
            let wideCatalog = state.mode == .widePagedCatalog || state.mode == .widePageTimeout
            let total = wideCatalog ? 4_501 : 501
            let limit = wideCatalog ? requested : 500
            let range = state.mode == .repeatedCatalog ? 0..<2 : min(offset, total)..<min(offset + limit, total)
            let songs = range.map { index in
                #"{"id":"song-\#(index)","title":"Song \#(index)","suffix":"mp3","path":"Artist/Album/Song \#(index).mp3","size":1024,"duration":180,"playCount":\#(index)}"#
            }.joined(separator: ",")
            respond(json: #"{"subsonic-response":{"status":"ok","searchResult3":{"song":[\#(songs)]}}}"#)
            return
        }
        guard url.path == "/rest/startScan.view" else {
            fail(.unsupportedURL)
            return
        }
        switch state.mode {
        case .success:
            respond(json: #"{"subsonic-response":{"status":"ok","scanStatus":{"scanning":true,"count":42,"lastScan":"2026-08-31T04:00:00Z"}}}"#)
        case .applicationPermissionDenied:
            respond(json: failedResponse(code: 50, message: "User is not authorized for the given operation"))
        case .applicationAuthenticationFailure:
            respond(json: failedResponse(code: 40, message: "Wrong credentials"))
        case .applicationUnsupported:
            respond(json: failedResponse(code: 0, message: "Unknown method startScan"))
        case .pagedCatalog, .widePagedCatalog, .widePageTimeout, .songPageFailure, .repeatedCatalog, .failedScanStatus:
            fail(.unsupportedURL)
        case .httpStatus(let statusCode):
            respond(statusCode: statusCode, json: "{}")
        case .urlError(let code):
            fail(code)
        }
    }

    override func stopLoading() {}

    private func failedResponse(code: Int, message: String) -> String {
        #"{"subsonic-response":{"status":"failed","error":{"code":\#(code),"message":"\#(message)"}}}"#
    }

    private func respond(statusCode: Int = 200, json: String) {
        guard let url = request.url,
              let response = HTTPURLResponse(
                url: url,
                statusCode: statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
              ) else {
            fail(.cannotParseResponse)
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(json.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    private func fail(_ code: URLError.Code) {
        client?.urlProtocol(self, didFailWithError: URLError(code))
    }
}

@MainActor
final class SubsonicCatalogEnrichmentTests: XCTestCase {
    func testSlowAlbumsDoNotBlockFirstSongsAndNextPageIsPrefetched() async throws {
        let host = UUID().uuidString.lowercased() + ".invalid"
        CatalogEnrichmentURLProtocol.configure(host: host, holdOffset: 0)
        let (source, session) = makeSource(host: host, store: nil)
        defer { session.invalidateAndCancel(); CatalogEnrichmentURLProtocol.remove(host) }
        let scanID = UUID()
        try await source.beginCatalogEnrichment(scanID: scanID, revision: "r1")
        let arrived = expectation(description: "first songs before album response")
        let task = Task {
            let page = try await source.songCatalogPage(from: "/", offset: 0)
            arrived.fulfill()
            return page
        }
        await fulfillment(of: [arrived], timeout: 3)
        CatalogEnrichmentURLProtocol.release(host)
        let page = try await task.value
        XCTAssertEqual(page.itemIDs, ["song-0"])
        let enrichmentValue = try await source.finishCatalogEnrichment(scanID: scanID, progress: nil)
        let enrichment = try XCTUnwrap(enrichmentValue)
        let enriched = enrichment.applying(to: try XCTUnwrap(page.songs.first?.song))
        XCTAssertEqual(enriched.albumArtistName, "Various Artists")
        let type = try XCTUnwrap(enriched.contentMetadata?.releaseType)
        XCTAssertEqual(AlbumReleaseClassification.categories(title: "纸灯", releaseTypes: [type]), [.singleEP, .live])
        XCTAssertEqual(enriched.serverAlbumDateAdded, Date(timeIntervalSince1970: 1_577_836_800))
        XCTAssertTrue(CatalogEnrichmentURLProtocol.offsets(host, albums: false).contains(1))
        XCTAssertEqual(CatalogEnrichmentURLProtocol.offsets(host, albums: true), [0, 1, 2])
        await source.endCatalogEnrichment(scanID: scanID)
    }

    func testRecreatedConnectorUsesCompleteSharedAlbumCache() async throws {
        let host = UUID().uuidString.lowercased() + ".invalid"
        CatalogEnrichmentURLProtocol.configure(host: host)
        let store = try SubsonicAlbumCatalogStore(path: ":memory:")
        for _ in 0..<2 {
            let (source, session) = makeSource(host: host, store: store)
            let id = UUID()
            try await source.beginCatalogEnrichment(scanID: id, revision: "r1")
            let page = try await source.songCatalogPage(from: "/", offset: 0)
            let enrichment = try await source.finishCatalogEnrichment(scanID: id, progress: nil)
            XCTAssertEqual(enrichment?.applying(to: page.songs[0].song).albumArtistName, "Various Artists")
            await source.endCatalogEnrichment(scanID: id)
            session.invalidateAndCancel()
        }
        XCTAssertEqual(CatalogEnrichmentURLProtocol.offsets(host, albums: true), [0, 1, 2])
        CatalogEnrichmentURLProtocol.remove(host)
    }

    func testCancelledAlbumWalkResumesAndOldCleanupCannotCancelNewScan() async throws {
        let host = UUID().uuidString.lowercased() + ".invalid"
        CatalogEnrichmentURLProtocol.configure(host: host, holdOffset: 1)
        let store = try SubsonicAlbumCatalogStore(path: ":memory:")
        let (source, session) = makeSource(host: host, store: store)
        defer { session.invalidateAndCancel(); CatalogEnrichmentURLProtocol.remove(host) }
        let firstID = UUID()
        try await source.beginCatalogEnrichment(scanID: firstID, revision: "r1")
        _ = try await source.songCatalogPage(from: "/", offset: 0)
        for _ in 0..<100 where !CatalogEnrichmentURLProtocol.offsets(host, albums: true).contains(1) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(CatalogEnrichmentURLProtocol.offsets(host, albums: true), [0, 1])
        await source.endCatalogEnrichment(scanID: firstID)
        CatalogEnrichmentURLProtocol.release(host)
        let secondID = UUID()
        try await source.beginCatalogEnrichment(scanID: secondID, revision: "r1")
        await source.endCatalogEnrichment(scanID: firstID)
        let result = try await source.finishCatalogEnrichment(scanID: secondID, progress: nil)
        XCTAssertEqual(result?.albums.count, 2)
        XCTAssertEqual(CatalogEnrichmentURLProtocol.offsets(host, albums: true), [0, 1, 0, 1, 2])
        await source.endCatalogEnrichment(scanID: secondID)
    }

    func testExcludedLibrariesStayExcludedDuringParallelAlbumRead() async throws {
        let host = UUID().uuidString.lowercased() + ".invalid"
        CatalogEnrichmentURLProtocol.configure(host: host, multipleLibraries: true)
        let (source, session) = makeSource(host: host, store: nil, excluded: ["1"])
        defer { session.invalidateAndCancel(); CatalogEnrichmentURLProtocol.remove(host) }
        let id = UUID()
        try await source.beginCatalogEnrichment(scanID: id, revision: "r1")
        let page = try await source.songCatalogPage(from: "/", offset: 0)
        let result = try await source.finishCatalogEnrichment(scanID: id, progress: nil)
        XCTAssertEqual(result?.applying(to: page.songs[0].song).serverLibraryID, "2")
        XCTAssertEqual(Set(CatalogEnrichmentURLProtocol.scopes(host)), ["2"])
        await source.endCatalogEnrichment(scanID: id)
    }

    func testOpenSubsonicMultiAlbumArtistsPreservedAcrossCatalogAndEnrichment() async throws {
        let host = UUID().uuidString.lowercased() + ".invalid"
        CatalogEnrichmentURLProtocol.configure(host: host, multiAlbumArtists: true)
        let (source, session) = makeSource(host: host, store: nil)
        defer { session.invalidateAndCancel(); CatalogEnrichmentURLProtocol.remove(host) }
        let id = UUID()
        try await source.beginCatalogEnrichment(scanID: id, revision: "r1")
        let page = try await source.songCatalogPage(from: "/", offset: 0)
        XCTAssertEqual(page.songs.count, 2)
        let tagged = try XCTUnwrap(page.songs.first { $0.song.title == "Joint Track" }?.song)
        let untagged = try XCTUnwrap(page.songs.first { $0.song.title == "Untagged Cut" }?.song)
        XCTAssertEqual(tagged.albumArtistName, "Bonez MC • RAF Camora")
        XCTAssertEqual(tagged.sourceAlbumArtistNames, ["Bonez MC", "RAF Camora"])
        XCTAssertEqual(tagged.sourceArtistNames, ["Bonez MC", "RAF Camora"])
        XCTAssertEqual(tagged.contentMetadata?.artistCredits?.compactMap(\.sourceArtistID), ["ar-bonez", "ar-raf"])
        XCTAssertEqual(tagged.displayArtistName(), "Bonez MC • RAF Camora")

        let enrichment = try await source.finishCatalogEnrichment(scanID: id, progress: nil)
        let enrichedTagged = try XCTUnwrap(enrichment?.applying(to: tagged))
        let enrichedUntagged = try XCTUnwrap(enrichment?.applying(to: untagged))
        XCTAssertEqual(enrichedTagged.contentMetadata?.artistCredits, tagged.contentMetadata?.artistCredits)
        XCTAssertEqual(enrichedTagged.sourceAlbumArtistNames, ["Bonez MC", "RAF Camora"])
        XCTAssertEqual(enrichedUntagged.albumArtistName, "Bonez MC • RAF Camora")
        XCTAssertEqual(enrichedUntagged.sourceAlbumArtistNames, ["Bonez MC", "RAF Camora"])
        await source.endCatalogEnrichment(scanID: id)
    }

    private func makeSource(host: String, store: SubsonicAlbumCatalogStore?, excluded: Set<String> = []) -> (SubsonicSource, URLSession) {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CatalogEnrichmentURLProtocol.self]
        let session = URLSession(configuration: config)
        return (SubsonicSource(sourceID: UUID().uuidString, sourceType: .navidrome, host: host, port: nil,
                               useSsl: true, basePath: nil, username: "qa", password: "qa",
                               excludedLibraryIDs: excluded, session: session, albumCatalogStore: store), session)
    }
}

private final class CatalogEnrichmentURLProtocol: URLProtocol, @unchecked Sendable {
    private struct State {
        var holdOffset: Int?
        var multipleLibraries = false
        var multiAlbumArtists = false
        var scopes: [String] = []
        var albumOffsets: [Int] = []
        var songOffsets: [Int] = []
        var pending: [CatalogEnrichmentURLProtocol] = []
    }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var states: [String: State] = [:]
    private var pendingBody: [String: Any] = [:]
    private var stopped = false
    static func configure(host: String, holdOffset: Int? = nil, multipleLibraries: Bool = false, multiAlbumArtists: Bool = false) {
        lock.withLock {
            states[host] = State(
                holdOffset: holdOffset,
                multipleLibraries: multipleLibraries,
                multiAlbumArtists: multiAlbumArtists
            )
        }
    }
    static func scopes(_ host: String) -> [String] { lock.withLock { states[host]?.scopes ?? [] } }
    static func offsets(_ host: String, albums: Bool) -> [Int] {
        lock.withLock { albums ? states[host]?.albumOffsets ?? [] : states[host]?.songOffsets ?? [] }
    }
    static func remove(_ host: String) { _ = lock.withLock { states.removeValue(forKey: host) } }
    static func release(_ host: String) {
        let pending = lock.withLock {
            let pending = states[host]?.pending ?? []
            states[host]?.pending = []
            states[host]?.holdOffset = nil
            return pending
        }
        for request in pending { request.respond(request.pendingBody) }
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url, let host = url.host else { return }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ key: String) -> String? { query.first { $0.name == key }?.value }
        switch url.lastPathComponent {
        case "ping.view": respond(["type": "navidrome", "openSubsonic": true])
        case "getMusicFolders.view":
            let multiple = Self.lock.withLock { Self.states[host]?.multipleLibraries == true }
            var folders: [[String: Any]] = [["id": 1, "name": "Music"]]
            if multiple { folders.append(["id": 2, "name": "Audiobooks"]) }
            respond(["musicFolders": ["musicFolder": folders]])
        case "search3.view":
            let albums = value("songCount") == "0"
            let offset = Int(value(albums ? "albumOffset" : "songOffset") ?? "0") ?? 0
            let multiAlbumArtists = Self.lock.withLock { Self.states[host]?.multiAlbumArtists == true }
            let body: [String: Any]
            if multiAlbumArtists {
                if albums {
                    body = ["searchResult3": ["album": offset == 0 ? [[
                        "id": "pap-2",
                        "name": "Palmen aus Plastik 2",
                        "artist": "Bonez MC • RAF Camora",
                        "artists": [["id": "ar-bonez", "name": "Bonez MC"], ["id": "ar-raf", "name": "RAF Camora"]],
                        "created": "2020-01-01T00:00:00Z"
                    ]] : []]]
                } else {
                    body = ["searchResult3": ["song": offset == 0 ? [
                        [
                            "id": "song-joint",
                            "albumId": "pap-2",
                            "album": "Palmen aus Plastik 2",
                            "title": "Joint Track",
                            "artist": "Bonez MC • RAF Camora",
                            "displayArtist": "Bonez MC • RAF Camora",
                            "artists": [["id": "ar-bonez", "name": "Bonez MC"], ["id": "ar-raf", "name": "RAF Camora"]],
                            "displayAlbumArtist": "Bonez MC • RAF Camora",
                            "albumArtists": [["id": "ar-bonez", "name": "Bonez MC"], ["id": "ar-raf", "name": "RAF Camora"]],
                            "suffix": "m4a"
                        ],
                        [
                            "id": "song-untagged",
                            "albumId": "pap-2",
                            "album": "Palmen aus Plastik 2",
                            "title": "Untagged Cut",
                            "artist": "Bonez MC",
                            "suffix": "m4a"
                        ]
                    ] : []]]
                }
            } else if albums {
                body = ["searchResult3": ["album": offset < 2 ? [["id": "album-\(offset)", "artist": "Various Artists", "created": "2020-01-01T00:00:00Z", "releaseTypes": ["single", "live"]]] : []]]
            } else {
                body = ["searchResult3": ["song": offset < 2 ? [["id": "song-\(offset)", "albumId": "album-\(offset)", "title": "Song", "artist": "Soloist", "suffix": "mp3"]] : []]]
            }
            pendingBody = body
            let held = Self.lock.withLock {
                Self.states[host]?.scopes.append(value("musicFolderId") ?? "")
                if albums { Self.states[host]?.albumOffsets.append(offset) }
                else { Self.states[host]?.songOffsets.append(offset) }
                if albums, Self.states[host]?.holdOffset == offset {
                    Self.states[host]?.pending.append(self)
                    return true
                }
                return false
            }
            if !held { respond(body) }
        default: respond(["error": ["code": 70, "message": "Unsupported fixture"]])
        }
    }
    override func stopLoading() { Self.lock.withLock { stopped = true } }
    private func respond(_ body: [String: Any]) {
        guard !Self.lock.withLock({ stopped }), let url = request.url else { return }
        var body = body
        body["status"] = body["error"] == nil ? "ok" : "failed"
        let data = try! JSONSerialization.data(withJSONObject: ["subsonic-response": body])
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}
