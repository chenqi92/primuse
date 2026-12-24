import Foundation
import os
import PrimuseKit
import XCTest
@testable import Primuse

/// 自动刷新不再把没变过的服务端歌单整份读一遍;拿不准的一律照旧整份读。
@MainActor
final class ServerPlaylistReadLedgerTests: XCTestCase {
    /// 服务器上此刻的歌单:清单一行和它的曲目。
    private struct Listing: Sendable {
        var id: String
        var name: String
        var trackIDs: [String]
        var updatedAt = 1
        var isComparable = true
        var fails = false

        /// 和飞牛一样:清单里看得到名字、曲目数、更新时间,看不到换了哪几首。
        var fingerprint: String { "\(id)|\(name)|\(trackIDs.count)|\(updatedAt)" }
    }

    private final class Server: UnchangedServerPlaylistSkippingConnector, @unchecked Sendable {
        let sourceID: String
        private let state = OSAllocatedUnfairLock(initialState: (listings: [Listing](), details: [String]()))

        init(sourceID: String, _ listings: [Listing]) {
            self.sourceID = sourceID
            state.withLock { $0.listings = listings }
        }

        func change(_ body: @Sendable (inout [Listing]) -> Void) { state.withLock { body(&$0.listings) } }
        /// 读过明细的歌单,读一次就清空。
        func takeDetails() -> [String] {
            state.withLock { state in
                defer { state.details = [] }
                return state.details
            }
        }

        func connect() async throws {}
        func disconnect() async {}
        func listFiles(at path: String) async throws -> [RemoteFileItem] { [] }
        func localURL(for path: String) async throws -> URL { throw URLError(.unsupportedURL) }
        func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { throw URLError(.unsupportedURL) }
        func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { throw URLError(.unsupportedURL) }
        func fetchServerPlaylists() async throws -> ServerPlaylistSnapshot { try await fetchServerPlaylists(progress: { _ in }) }
        func fetchServerPlaylists(progress: @escaping ServerPlaylistProgress) async throws -> ServerPlaylistSnapshot {
            try await fetchServerPlaylists(isUnchanged: { _, _ in false }, progress: progress)
        }
        func fetchServerPlaylists(
            isUnchanged: @escaping ServerPlaylistUnchangedCheck, progress: @escaping ServerPlaylistProgress
        ) async throws -> ServerPlaylistSnapshot {
            let listings = state.withLock { $0.listings }
            var read: [ServerPlaylist] = []
            var failed = Set<String>()
            var unchanged = Set<String>()
            for listing in listings {
                if listing.isComparable, isUnchanged(listing.id, listing.fingerprint) {
                    unchanged.insert(listing.id)
                    continue
                }
                state.withLock { $0.details.append(listing.id) }
                guard !listing.fails else {
                    failed.insert(listing.id)
                    continue
                }
                let playlist = ServerPlaylist(
                    id: listing.id, name: listing.name, trackIDs: listing.trackIDs,
                    tracks: listing.trackIDs.map { ExternalPlaylistTrack(title: "Title \($0)", artists: ["Lantern Keeper"], externalID: $0) }
                )
                read.append(playlist)
                await progress(playlist)
            }
            return ServerPlaylistSnapshot(
                playlists: read, failedPlaylistIDs: failed, unchangedPlaylistIDs: unchanged,
                indexFingerprints: Dictionary(uniqueKeysWithValues: listings.filter(\.isComparable).map { ($0.id, $0.fingerprint) })
            )
        }
    }

    private struct Fixture {
        let root: URL
        let library: MusicLibrary
        var source: MusicSource
        let server: Server
        var ledger: ServerPlaylistReadLedger
        var now = Date(timeIntervalSinceReferenceDate: 800_000_000)

        var ledgerURL: URL { root.appendingPathComponent("reads.json") }
        func localID(_ id: String) -> String { ServerPlaylistIdentity.playlistID(sourceID: source.id, serverPlaylistID: id) }

        @MainActor @discardableResult
        func refresh(automatic: Bool = true, after hours: Double = 0) async -> ServerPlaylistSyncService.SyncResult {
            let source = source
            let server = server
            let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in server })
            return await ServerPlaylistSyncService.sync(
                source: source, sourceManager: manager, library: library, automaticRefresh: automatic,
                readLedger: ledger, now: now.addingTimeInterval(hours * 3_600)
            )
        }
    }

    nonisolated private static let listings = [
        Listing(id: "harbor", name: "Paper Harbor", trackIDs: ["1", "2", "3"]),
        Listing(id: "compass", name: "Quiet Compass", trackIDs: ["2", "4"]),
        Listing(id: "empty", name: "Empty Shelf", trackIDs: []),
    ]

    private func makeLibrary(_ root: URL, name: String = "Library", sourceID: String) async -> MusicLibrary {
        let library = makePlaylistFixtureLibrary(at: root.appendingPathComponent(name))
        await library.addSongsAndWaitForCatalog((1...6).map {
            Song(id: "song-\($0)", title: "Title \($0)", artistName: "Lantern Keeper", fileFormat: .flac,
                 filePath: "/songs/\($0).flac", sourceID: sourceID)
        })
        return library
    }

    private func makeFixture(_ listings: [Listing] = ServerPlaylistReadLedgerTests.listings) async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("PlaylistReads-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let source = MusicSource(id: UUID().uuidString, name: "Fixture", type: .fnMusic, host: "https://fixture.invalid", username: "keeper")
        return Fixture(
            root: root, library: await makeLibrary(root, sourceID: source.id), source: source,
            server: Server(sourceID: source.id, listings), ledger: ServerPlaylistReadLedger(url: root.appendingPathComponent("reads.json"))
        )
    }

    /// 读全一遍,确认都落好了、下一次一张都不用读。
    private func makeSettledFixture(_ listings: [Listing] = ServerPlaylistReadLedgerTests.listings) async throws -> Fixture {
        let fixture = try await makeFixture(listings)
        await fixture.refresh()
        XCTAssertEqual(fixture.server.takeDetails(), listings.map(\.id))
        await fixture.refresh()
        XCTAssertEqual(fixture.server.takeDetails(), [])
        return fixture
    }

    func testUnchangedPlaylistsAreNotReadAndTheirMirrorsStayByteForByteTheSame() async throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys // 不排序时同一份内容两次编码的键序可以不同
        let fixture = try await makeSettledFixture()
        XCTAssertEqual(fixture.library.rawSongIDs(forPlaylist: fixture.localID("harbor")), ["song-1", "song-2", "song-3"])
        let mirrors = try encoder.encode(fixture.library.allPlaylists)
        let members = fixture.library.playlistSongIDs
        let revision = fixture.library.playlistMembershipRevision
        let file = try Data(contentsOf: fixture.ledgerURL)
        let writes = await fixture.ledger.writeCount
        XCTAssertEqual(writes, 1, "written after the read, not after a refresh that found nothing new")
        for hour in 1...3 { await fixture.refresh(after: Double(hour)) }
        XCTAssertEqual(fixture.server.takeDetails(), [])
        XCTAssertEqual(try encoder.encode(fixture.library.allPlaylists), mirrors)
        XCTAssertEqual(fixture.library.playlistSongIDs, members)
        XCTAssertEqual(fixture.library.playlistMembershipRevision, revision)
        XCTAssertEqual(try Data(contentsOf: fixture.ledgerURL), file)
        let writesAfter = await fixture.ledger.writeCount
        XCTAssertEqual(writesAfter, 1)
    }

    /// 记下的过了重新启动还在:发热的正是每一次冷启动。
    func testTheNextLaunchStillKnowsWhatWasRead() async throws {
        var fixture = try await makeSettledFixture()
        fixture.ledger = ServerPlaylistReadLedger(url: fixture.ledgerURL)
        await fixture.refresh(after: 1)
        XCTAssertEqual(fixture.server.takeDetails(), [])
    }

    func testOnlyThePlaylistThatChangedInTheIndexIsRead() async throws {
        let fixture = try await makeSettledFixture()
        fixture.server.change { $0[0].trackIDs = ["1", "2", "3", "5"] }
        await fixture.refresh()
        XCTAssertEqual(fixture.server.takeDetails(), ["harbor"], "another track count")
        XCTAssertEqual(fixture.library.rawSongIDs(forPlaylist: fixture.localID("harbor")), ["song-1", "song-2", "song-3", "song-5"])

        fixture.server.change { $0[1].name = "Loud Compass" }
        await fixture.refresh()
        XCTAssertEqual(fixture.server.takeDetails(), ["compass"], "another name")
        XCTAssertEqual(fixture.library.playlist(id: fixture.localID("compass"))?.name, "Loud Compass")

        fixture.server.change { $0[0].updatedAt = 2; $0[0].trackIDs = ["1", "2", "3", "6"] }
        await fixture.refresh()
        XCTAssertEqual(fixture.server.takeDetails(), ["harbor"], "another time")
        XCTAssertEqual(fixture.library.rawSongIDs(forPlaylist: fixture.localID("harbor")).last, "song-6")
        await fixture.refresh()
        XCTAssertEqual(fixture.server.takeDetails(), [])
    }

    /// 换了一首、清单里什么都没变:最多十二个小时之后照样读到。
    func testNothingIsTrustedForLongerThanTwelveHours() async throws {
        let fixture = try await makeSettledFixture()
        fixture.server.change { $0[0].trackIDs = ["1", "2", "6"] }
        await fixture.refresh(after: 11.99)
        XCTAssertEqual(fixture.server.takeDetails(), [])
        XCTAssertEqual(fixture.library.rawSongIDs(forPlaylist: fixture.localID("harbor")).last, "song-3")
        await fixture.refresh(after: 12)
        XCTAssertEqual(fixture.server.takeDetails(), ["harbor", "compass", "empty"])
        XCTAssertEqual(fixture.library.rawSongIDs(forPlaylist: fixture.localID("harbor")).last, "song-6")
        await fixture.refresh(after: 23)
        XCTAssertEqual(fixture.server.takeDetails(), [], "twelve hours from the last read")
        await fixture.refresh(after: 1)
        XCTAssertEqual(fixture.server.takeDetails().count, 3, "a clock set back proves nothing")
    }

    /// 扫描收尾(用户手动扫描也走这里)照旧整份读,读完的下一次自动刷新认。
    func testAReadThatIsNotAutomaticReadsEverything() async throws {
        let fixture = try await makeSettledFixture()
        fixture.server.change { $0[0].trackIDs = ["1", "2", "6"] }
        await fixture.refresh(automatic: false, after: 1)
        XCTAssertEqual(fixture.server.takeDetails(), ["harbor", "compass", "empty"])
        XCTAssertEqual(fixture.library.rawSongIDs(forPlaylist: fixture.localID("harbor")).last, "song-6")
        await fixture.refresh(after: 12.5)
        XCTAssertEqual(fixture.server.takeDetails(), [])
    }

    func testAnotherAccountOrAddressIsReadInFull() async throws {
        let original = try await makeSettledFixture()
        var fixture = original
        fixture.source.username = "someone-else"
        await fixture.refresh()
        XCTAssertEqual(fixture.server.takeDetails().count, 3)
        fixture = original
        fixture.source.host = "https://other.invalid"
        await fixture.refresh()
        XCTAssertEqual(fixture.server.takeDetails().count, 3)
    }

    func testAPlaylistRemovedOnTheServerGoesAwayAndTheOthersStay() async throws {
        let fixture = try await makeSettledFixture()
        fixture.server.change { $0.remove(at: 1) }
        await fixture.refresh()
        XCTAssertEqual(fixture.server.takeDetails(), [])
        XCTAssertNil(fixture.library.playlist(id: fixture.localID("compass")))
        XCTAssertEqual(Set(fixture.library.serverPlaylistMirrors(sourceID: fixture.source.id).keys),
                       [fixture.localID("harbor"), fixture.localID("empty")])
        XCTAssertEqual(fixture.library.rawSongIDs(forPlaylist: fixture.localID("harbor")).count, 3)
        // 又建回来的是新的一张。
        fixture.server.change { $0.append(Self.listings[1]) }
        await fixture.refresh()
        XCTAssertEqual(fixture.server.takeDetails(), ["compass"])
    }

    func testAFailedReadKeepsTheMirrorAndIsTriedAgain() async throws {
        let fixture = try await makeSettledFixture()
        fixture.server.change { $0[0].updatedAt = 9; $0[0].fails = true }
        for _ in 0..<2 {
            await fixture.refresh()
            XCTAssertEqual(fixture.server.takeDetails(), ["harbor"])
            XCTAssertEqual(fixture.library.rawSongIDs(forPlaylist: fixture.localID("harbor")).count, 3, "kept as it was")
            XCTAssertNotNil(fixture.library.playlist(id: fixture.localID("compass")))
        }
        fixture.server.change { $0[0].fails = false }
        await fixture.refresh()
        XCTAssertEqual(fixture.server.takeDetails(), ["harbor"])
        await fixture.refresh()
        XCTAssertEqual(fixture.server.takeDetails(), [])
    }

    /// 本机的镜像不是当时落下去的那一份:被改过、曲库是新建的(换设备、清空重来)。
    func testAMirrorThatIsNotTheOneWrittenDownIsReadAgain() async throws {
        var fixture = try await makeSettledFixture()
        fixture.library.replaceMirrorPlaylistSongs(playlistID: fixture.localID("harbor"), songIDs: ["song-1"], coverArtPath: nil)
        await fixture.library.waitForPendingIndex()
        XCTAssertEqual(fixture.library.rawSongIDs(forPlaylist: fixture.localID("harbor")), ["song-1"])
        await fixture.refresh()
        XCTAssertEqual(fixture.server.takeDetails(), ["harbor"])
        XCTAssertEqual(fixture.library.rawSongIDs(forPlaylist: fixture.localID("harbor")).count, 3)

        let rebuilt = await makeLibrary(fixture.root, name: "Rebuilt", sourceID: fixture.source.id)
        fixture = Fixture(root: fixture.root, library: rebuilt, source: fixture.source, server: fixture.server, ledger: fixture.ledger)
        await fixture.refresh()
        XCTAssertEqual(fixture.server.takeDetails().count, 3)
        XCTAssertEqual(rebuilt.rawSongIDs(forPlaylist: fixture.localID("harbor")).count, 3)
    }

    /// 只在本机隐藏的歌单还是那一份,不用因此重读;取消隐藏时内容还在。
    func testAHiddenPlaylistStaysAsItIs() async throws {
        let fixture = try await makeSettledFixture()
        fixture.library.hideMirrorPlaylist(id: fixture.localID("harbor"))
        await fixture.library.waitForPendingIndex()
        await fixture.refresh()
        XCTAssertEqual(fixture.server.takeDetails(), [])
        XCTAssertEqual(fixture.library.rawSongIDs(forPlaylist: fixture.localID("harbor")).count, 3)
        XCTAssertEqual(fixture.library.hiddenMirrorPlaylists(forSourceID: fixture.source.id).count, 1)
    }

    /// 还有对不上的曲目时,曲库一变就重新对一遍;没变就不读。
    func testAPlaylistWithUnmatchedTracksIsReadAgainOnceTheLibraryChanges() async throws {
        var listings = Self.listings
        listings[1].trackIDs = ["2", "77"]
        let fixture = try await makeSettledFixture(listings)
        XCTAssertEqual(fixture.library.rawSongIDs(forPlaylist: fixture.localID("compass")).count, 2)
        await fixture.library.addSongsAndWaitForCatalog([
            Song(id: "song-other", title: "An Unrelated Arrival", fileFormat: .flac, filePath: "Music/88.flac", sourceID: "elsewhere")
        ])
        await fixture.refresh()
        XCTAssertEqual(fixture.server.takeDetails(), ["compass"])
        await fixture.refresh()
        XCTAssertEqual(fixture.server.takeDetails(), [])
    }

    /// 清单一行看不出变没变的(没有曲目数、没有更新时间)每次都读。
    func testAnIndexRowThatProvesNothingIsAlwaysRead() async throws {
        var listings = Self.listings
        listings[2].isComparable = false
        let fixture = try await makeFixture(listings)
        await fixture.refresh()
        _ = fixture.server.takeDetails()
        for _ in 0..<2 {
            await fixture.refresh()
            XCTAssertEqual(fixture.server.takeDetails(), ["empty"])
        }
    }
}
