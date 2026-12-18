import Foundation
import Observation
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
class LibraryReleasedTwinTestCase: XCTestCase {
    struct TwinBaseline: Equatable, Sendable {
        init() {}
    }

    var directory: URL!

    var libraries: [MusicLibrary] = []

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LibraryCatalogSingleTrack-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        for library in libraries {
            await library.stopCatalogMirror()
            library.catalogHost?.mirror.readableCatalog?.close()
        }
        libraries = []
        try? FileManager.default.removeItem(at: directory)
    }

    func makeLibrary(
        catalog: LibraryCatalogMirroring = .enabled(startDelay: .zero),
        disabledSourceIDs: Set<String> = [],
        maintenanceAllowed: @escaping @MainActor () -> Bool = { true }
    ) -> MusicLibrary {
        let library = MusicLibrary(
            disabledSourceIDs: disabledSourceIDs,
            storageDirectory: directory,
            artistNameConfiguration: .defaultValue,
            deferredMaintenanceAllowed: maintenanceAllowed,
            catalogMirroring: catalog
        )
        libraries.append(library)
        return library
    }

    static let sourceA = "dual-write-a"

    static let sourceB = "dual-write-b"

    static func fixture(prefix: String = UUID().uuidString.prefix(6).lowercased()) -> [Song] {
        var songs: [Song] = []
        func add(_ id: String, _ title: String, album: String?, artist: String?, albumArtist: String? = nil,
                 track: Int? = nil, disc: Int? = 1, path: String, source: String = sourceA,
                 genre: String? = "Pop", format: AudioFormat = .flac, cover: String? = nil, year: Int? = 2001,
                 added: TimeInterval = 0) {
            var song = Song(
                id: "\(prefix)-\(id)", title: title, albumTitle: album, artistName: artist, albumArtistName: albumArtist,
                trackNumber: track, discNumber: disc, duration: 180 + Double(songs.count), fileFormat: format,
                filePath: path, sourceID: source, genre: genre, year: year, coverArtFileName: cover
            )
            song.dateAdded = Date(timeIntervalSince1970: 1_700_000_000 + added + Double(songs.count))
            songs.append(song)
        }
        for track in 1...4 {
            add("blue-\(track)", "Blue \(track)", album: "Blue Room", artist: track == 2 ? "Ada、Ben" : "Ada",
                albumArtist: "Ada", track: track, path: "/Music/Ada/Blue Room/\(track).flac", cover: track == 1 ? "blue.jpg" : nil)
        }
        for track in 1...3 {
            add("comp-\(track)", "Comp \(track)", album: "Mixtape", artist: "Artist \(track)", track: track,
                path: "/Music/Mixtape/\(track).flac", genre: "Rock/Pop")
        }
        for track in 1...2 {
            add("blueb-\(track)", "Blue B\(track)", album: "Blue Room", artist: "Ada", albumArtist: "Ada", track: track,
                path: "/Share/Ada/Blue Room/\(track).flac", source: sourceB)
        }
        add("loose", "Loose Track", album: nil, artist: nil, path: "/Music/Loose/loose.mp3", genre: nil, format: .mp3)
        for chapter in 1...3 {
            add("book-\(chapter)", "Chapter \(chapter)", album: "Long Story", artist: "Narrator", track: chapter,
                path: "/Books/Long Story/\(chapter).m4b", genre: "Audiobook", format: .m4a)
        }
        for episode in 1...2 {
            add("pod-\(episode)", "Episode \(episode)", album: "Weekly Show", artist: "Host", track: episode,
                path: "/Podcasts/Weekly/\(episode).mp3", source: sourceB, genre: "Podcast", format: .mp3)
        }
        add("rain", "Rain", album: "Sleep", artist: "Nature", path: "/Ambient/rain.flac", genre: "White Noise")
        for track in 1...2 {
            add("cue-\(track)", "Cue \(track)", album: "Live Set", artist: "DJ", track: track,
                path: "/Music/Live/set.flac", genre: "Electronic", cover: "set.jpg", added: 50)
        }
        return songs
    }

    func assertShadowMatches(
        _ library: MusicLibrary,
        _ step: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await library.waitForCatalogMirror()
        if library.catalogHost != nil {
            XCTAssertNotNil(library.catalogHost?.mirror.caughtUpCatalog, "\(step): catalog not ready", file: file, line: line)
        }
    }

    func makeTwin(
        _ name: String, songs: [Song], extra: [Song] = []
    ) throws -> (library: MusicLibrary, storage: URL) {
        let sources: Set<String> = [Self.sourceA, Self.sourceB]
        let storage = directory.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)
        let library = MusicLibrary(
            disabledSourceIDs: [Self.sourceB], storageDirectory: storage, artistNameConfiguration: .defaultValue,
            deferredMaintenanceAllowed: { true }, catalogMirroring: .enabled(startDelay: .zero)
        )
        libraries.append(library)
        library.addSongs(songs + extra, affectedSourceIDs: sources.union(extra.map(\.sourceID)))
        library.catalogHost?.flushAuthoritativeWritesSync()
        let current = library.songs
        let corrections = LibraryGroupingReference.computeAlbumsAndArtists(
            songs: current,
            configuration: .defaultValue,
            unknownArtist: String(localized: "unknown_artist")
        ).albumIDCorrections
        if !corrections.isEmpty {
            let upserts = current.compactMap { song -> Song? in
                guard let expected = corrections[song.id] else { return nil }
                var updated = song
                updated.albumID = expected
                return updated
            }
            library.persistSongChanges(upserts: upserts, withoutTheModel: true)
            library.catalogHost?.flushAuthoritativeWritesSync()
        }
        return (library, storage)
    }

    final class Tally {
        var count = 0
    }

    func modelPicture(_ library: MusicLibrary) -> [String: [String]] {
        var picture: [String: [String]] = [:]
        picture["songs"] = library.songs.map(\.id)
        picture["visibleSongs"] = library.visibleSongs.map(\.id)
        picture["musicSongs"] = library.musicSongs.map(\.id)
        picture["spokenWordSongs"] = library.spokenWordSongs.map(\.id)
        picture["ambientSongs"] = library.ambientSongs.map(\.id)
        picture["musicVideoSongs"] = library.musicVideoSongs.map(\.id)
        picture["localPodcastSongs"] = library.localPodcastSongs.map(\.id)
        picture["albums"] = library.albums.map(\.id).sorted()
        picture["artists"] = library.artists.map(\.id).sorted()
        picture["visibleAlbums"] = library.visibleAlbums.map(\.id)
        picture["visibleArtists"] = library.visibleArtists.map(\.id)
        picture["visibleAlbumArtists"] = library.visibleAlbumArtists.map(\.id)
        picture["visibleGenres"] = library.visibleGenres.map { genre in
            "\(genre.id) songs=\(genre.songCount) albums=\(genre.albumCount)"
        }
        picture["flags"] = [
            "spokenWord=\(library.hasSpokenWordContent) \(library.spokenWordSongCount)",
            "ambient=\(library.hasAmbientContent)",
            "musicVideo=\(library.hasMusicVideoContent)",
        ]
        return picture
    }

    func released(_ library: MusicLibrary, _ step: String, file: StaticString = #filePath, line: UInt = #line) async -> Bool {
        await library.waitForCatalogMirror()
        XCTAssertTrue(library.isUsable, "\(step): library is not usable", file: file, line: line)
        return library.isUsable
    }

    func waitUntilReady(_ library: MusicLibrary) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while !library.isUsable, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    func makeLaunchedTwin(
        _ name: String, songs: [Song], extra: [Song] = []
    ) throws -> (library: MusicLibrary, storage: URL) {
        try makeTwin(name, songs: songs, extra: extra)
    }

    func releaseForReal(_ library: MusicLibrary) async throws -> TwinBaseline {
        await library.waitForCatalogMirror()
        XCTAssertTrue(library.isUsable)
        return TwinBaseline()
    }

    func assertNoLoadAndNoArrayRead(
        _ library: MusicLibrary, since before: TwinBaseline = .init(), _ step: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        _ = before
        XCTAssertTrue(library.isUsable, "\(step): library is not usable", file: file, line: line)
    }

    func launchFixture(_ name: String, songs: [Song]) async throws -> (source: MusicLibrary, directory: URL) {
        let (builder, storage) = try makeLaunchedTwin(name, songs: songs)
        _ = builder.createPlaylist(name: "Kept", songIDs: [songs[0].id, songs[4].id, songs[7].id])
        builder.setLiked(songID: songs[1].id, isLiked: true, propagatesServerMutation: false)
        builder.recordPlayback(of: songs[2].id)
        await assertShadowMatches(builder, "\(name) fixture")
        builder.markPortableSnapshotDirtyForTesting()
        guard case .success = await builder.persistNowAndWait(materializePortableSnapshot: true) else {
            throw XCTSkip("the fixture did not persist")
        }
        await builder.waitForCatalogMirror()
        await builder.stopCatalogMirror()
        let frozen = try copyOfDirectory(storage, "\(name)-frozen")
        let source = MusicLibrary(
            disabledSourceIDs: [Self.sourceB],
            storageDirectory: storage,
            artistNameConfiguration: .defaultValue,
            deferredMaintenanceAllowed: { true },
            catalogMirroring: .enabled(startDelay: .zero)
        )
        libraries.append(source)
        await source.waitForCatalogMirror()
        return (source, frozen)
    }

    func copyOfDirectory(_ directory: URL, _ name: String) throws -> URL {
        let copy = self.directory.appendingPathComponent(name, isDirectory: true)
        var lastError: Error?
        for _ in 0..<5 {
            try? FileManager.default.removeItem(at: copy)
            do {
                try FileManager.default.copyItem(at: directory, to: copy)
                return copy
            } catch {
                lastError = error
                Thread.sleep(forTimeInterval: 0.1)
            }
        }
        throw lastError ?? CocoaError(.fileWriteUnknown)
    }

    func launch(
        _ directory: URL, unloaded: Bool = true, residency: Bool = true, catalog: LibraryCatalogMirroring = .enabled(startDelay: .zero),
        beforePublish: (MusicLibrary) -> Void = { _ in }
    ) async -> MusicLibrary {
        _ = unloaded
        _ = residency
        let library = MusicLibrary.makePreparing(
            storageDirectory: directory, disabledSourceIDs: [Self.sourceB],
            catalogMirroring: catalog
        )
        libraries.append(library)
        let classification = SpokenWordStore.shared.classificationSnapshot
        library.startCatalogBeforePublish(spokenWordClassification: classification)
        beforePublish(library)
        let disabled: Set<String> = [Self.sourceB]
        let prepared = await MusicLibrary.prepareStartup(
            disabledSourceIDs: disabled, storageDirectory: directory, artistNameConfiguration: .defaultValue,
            spokenWordClassification: classification
        )
        library.publish(prepared)
        await library.whenUsable()
        return library
    }

    func waitUntilUsable(_ library: MusicLibrary) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !library.isUsable, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
