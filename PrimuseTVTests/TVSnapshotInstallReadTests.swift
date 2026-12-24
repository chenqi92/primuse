#if os(tvOS)
import CryptoKit
import Foundation
import PrimuseKit
import SQLite3
import UIKit
import XCTest
@testable import PrimuseTV

/// 装手机或 iCloud 快照前读电视本机扫过的歌:要么读到整份,要么这次不装。以前读到一半出错就把前半截当整份,
/// 漏掉的歌随整库替换从目录删掉,歌单成员、喜欢、最近播放跟着清掉。
@MainActor
final class TVSnapshotInstallReadTests: XCTestCase {
    func testScannedSongsAreReadWholeOrNotAtAll() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TVSnapshotInstallReadTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let defaultsName = "TVSnapshotInstallReadTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let sources = SourcesStore(storageDirectoryURL: directory)
        let library = MusicLibrary(storageDirectory: directory)
        let scannedA = MusicSource(id: "tv-scanned-a", name: "A", type: .local)
        let scannedB = MusicSource(id: "tv-scanned-b", name: "B", type: .local)
        let phone = MusicSource(id: "phone-only", name: "Phone", type: .local)
        for source in [scannedA, scannedB, phone] { try sources.addDurably(source) }
        defaults.set([scannedA.id, scannedB.id], forKey: "tv.scannedSourceIDs")
        func song(_ id: String, _ source: MusicSource) -> Song {
            Song(id: id, title: "Track \(id)", fileFormat: .mp3, filePath: "/Music/\(id).mp3", sourceID: source.id)
        }
        library.addSongs([song("tv-a", scannedA), song("tv-b", scannedB), song("tv-b-bad", scannedB), song("phone", phone)])
        await library.waitForCatalogMirror()
        let store = TVStore(sourcesStore: sources, library: library, defaults: defaults,
                            sessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")))

        let whole = await store.locallyScannedSongs(settle: .seconds(5))
        XCTAssertEqual(whole.map { Set($0.map(\.id)) }, ["tv-a", "tv-b", "tv-b-bad"])

        // 目录落不定(路上的写等不到确认、冻着读者):不答,也不拿半份。
        MusicLibrary.serverSyncReadsCannotAnswerForTesting = true
        let unsettled = await store.locallyScannedSongs(settle: .zero)
        MusicLibrary.serverSyncReadsCannotAnswerForTesting = false
        XCTAssertNil(unsettled)

        // 目录读不了。
        library.catalogHost?.mirror.holdUnreadableForTesting(true)
        let unreadable = await store.locallyScannedSongs(settle: .milliseconds(300))
        library.catalogHost?.mirror.holdUnreadableForTesting(false)
        XCTAssertNil(unreadable)

        // 第二个源读到一半解码出错:以前收下第一个源的歌就当整份,`tv-b` 随后被整库替换删掉。
        let path = try XCTUnwrap(library.catalogHost?.mirror.caughtUpCatalog?.path)
        try execute("UPDATE song SET fileFormat = 'not-a-format' WHERE id = 'tv-b-bad'", at: path)
        let partial = await store.locallyScannedSongs(settle: .seconds(5))
        XCTAssertNil(partial)
    }

    // MARK: - Transferred covers under the reference the song displays

    private struct CoverFixture {
        let root: URL
        let sender: MetadataAssetStore
        let receiver: MetadataAssetStore

        init() throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("TVSnapshotCoverTests-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            sender = MetadataAssetStore(storageDirectory: root.appendingPathComponent("sender"))
            receiver = MetadataAssetStore(storageDirectory: root.appendingPathComponent("receiver"))
        }

        func song(_ id: String) -> Song {
            Song(id: id, title: "Track \(id)", fileFormat: .mp3, filePath: "/Music/\(id).mp3", sourceID: "phone")
        }

        func snapshot(_ songs: [Song]) throws -> Data {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            return try JSONSerialization.data(withJSONObject: [
                "songs": JSONSerialization.jsonObject(with: encoder.encode(songs)), "playlists": []
            ])
        }

        /// PNG is converted for transport (its hash changes); a small JPEG travels unchanged.
        func image(_ color: UIColor, jpeg: Bool = false) throws -> Data {
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let image = UIGraphicsImageRenderer(size: CGSize(width: 32, height: 16), format: format).image { context in
                color.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 32, height: 16))
            }
            return try XCTUnwrap(jpeg ? image.jpegData(compressionQuality: 0.8) : image.pngData())
        }

        func transported(_ reference: String) throws -> Data {
            let identity = try XCTUnwrap(sender.coverContentIdentifier(named: reference))
            return try XCTUnwrap(sender.preparePortableCover(named: reference, contentIdentifier: identity)?.data)
        }

        /// The catalog import the cloud and LAN installs use; returns the songs as the TV stores them.
        func install(_ payload: Data, named name: String = "install") throws -> (catalog: LibraryCatalog, songs: [String: Song]) {
            let directory = root.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let url = directory.appendingPathComponent("incoming.json")
            try payload.write(to: url)
            let catalog = try LibraryCatalog(path: directory.appendingPathComponent("library-catalog.sqlite").path)
            _ = try LibrarySnapshotSync.importSnapshotIntoCatalogStreaming(
                snapshotURL: url, destinationDirectory: directory, existingCatalog: catalog, assetStore: receiver
            )
            var songs: [String: Song] = [:]
            try catalog.forEachSong(.everything) { _, song in
                songs[song.id] = song
                return true
            }
            return (catalog, songs)
        }

        func displayed(_ song: Song?) -> Data? {
            receiver.displayCoverData(songID: song?.id, reference: song?.coverArtFileName)
        }

        func cleanup() { try? FileManager.default.removeItem(at: root) }
    }

    private func contentID(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// A song whose cover the sender stored under an attributed reference.
    private func storedSong(
        _ id: String, _ color: UIColor, jpeg: Bool = false, origin: StoredArtworkOrigin = .embedded,
        in fixture: CoverFixture
    ) async throws -> Song {
        var song = fixture.song(id)
        let data = try fixture.image(color, jpeg: jpeg)
        let reference = await fixture.sender.storeAttributedCover(data, songID: id, origin: origin)
        song.coverArtFileName = try XCTUnwrap(reference)
        return song
    }

    func testStreamingInstallDisplaysEmbeddedSidecarScrapedAndSelectedCovers() async throws {
        let fixture = try CoverFixture()
        defer { fixture.cleanup() }
        let colors: [UIColor] = [.red, .green, .blue, .orange]
        var songs: [Song] = []
        for (origin, color) in zip(StoredArtworkOrigin.allCases, colors) {
            for jpeg in [false, true] {
                var song = fixture.song("\(origin.rawValue)-\(jpeg)")
                let stored = await fixture.sender.storeAttributedCover(
                    try fixture.image(color, jpeg: jpeg), songID: song.id, origin: origin
                )
                song.coverArtFileName = try XCTUnwrap(stored)
                songs.append(song)
            }
        }
        let prepared = await MusicLibrary.preparePortableSnapshotDataIncludingArtworkAssets(
            try fixture.snapshot(songs), assetStore: fixture.sender
        )
        let payload = try XCTUnwrap(prepared).data
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: payload) as? [String: Any])
        let carried = try XCTUnwrap(object["artworkCacheReferences"] as? [String: String])
        let received = try fixture.install(payload).songs
        XCTAssertEqual(received.count, songs.count)
        for song in songs {
            let reference = try XCTUnwrap(song.coverArtFileName)
            XCTAssertEqual(received[song.id]?.coverArtFileName, reference)
            // Only a converted image needs an entry; an unchanged original is recognised by its hash.
            let converted = StoredArtworkOrigin.resolve(reference) != .selected && song.id.hasSuffix("false")
            XCTAssertEqual(carried[reference] != nil, converted, song.id)
            let expected = try StoredArtworkOrigin.resolve(reference) == .selected
                ? fixture.sender.readCoverData(named: reference) : fixture.transported(reference)
            XCTAssertEqual(fixture.displayed(received[song.id]), expected, song.id)
        }
    }

    func testStagedLANBatchesDisplayTheChosenCoverInsteadOfAStaleMirror() async throws {
        let fixture = try CoverFixture()
        defer { fixture.cleanup() }
        var songs: [Song] = []
        for (id, color) in [("current", UIColor.red), ("stale", .blue), ("lost", .green)] {
            var song = fixture.song(id)
            let stored = await fixture.sender.storeAttributedCover(
                try fixture.image(color), songID: id, origin: .embedded
            )
            song.coverArtFileName = try XCTUnwrap(stored)
            songs.append(song)
        }
        // Another writer replaced two mirrors; one of those songs also lost its chosen file.
        for id in ["stale", "lost"] { fixture.sender.storeCoverSync(try fixture.image(.purple), for: id) }
        let lost = try XCTUnwrap(songs[2].coverArtFileName)
        try FileManager.default.removeItem(at: fixture.sender.artworkDirectoryURL.appendingPathComponent(lost))
        // A legacy row names its own song cover, which needs no chosen reference.
        var legacy = fixture.song("legacy")
        fixture.sender.storeCoverSync(try fixture.image(.orange), for: legacy.id)
        legacy.coverArtFileName = fixture.sender.expectedCoverFileName(for: legacy.id)
        songs.append(legacy)
        let snapshot = try fixture.snapshot(songs)
        let gathered = await MusicLibrary.collectPortableArtwork(fromSnapshotData: snapshot, assetStore: fixture.sender)
        let artwork = try XCTUnwrap(gathered)
        XCTAssertNil(artwork.references[lost])

        // The library stage carries no covers; the batches follow it.
        let installed = try fixture.install(snapshot)
        let eligible = try LibrarySnapshotSync.portableArtworkEligibleNamesFromCatalog(
            installed.catalog, assetStore: fixture.receiver
        )
        let batches = LANArtworkBatch.batches(
            customAssets: artwork.customAssets, cachedAssets: artwork.cachedAssets,
            references: artwork.references, maximumRawBytes: 1
        )
        XCTAssertEqual(batches.count, 4)
        func restore(_ artwork: LANArtworkBatch, eligible: PortableCoverEligibility) -> Int {
            MusicLibrary.restorePortableArtwork(
                customAssets: artwork.customAssets, cachedAssets: artwork.cachedAssets,
                references: artwork.references, eligibleNames: eligible, assetStore: fixture.receiver
            ).cached
        }
        var written = 0
        for batch in batches {
            let received = try XCTUnwrap(LANArtworkBatch.decode(try batch.jsonData()))
            written += restore(received, eligible: eligible)
            XCTAssertEqual(restore(received, eligible: eligible), 0, "A repeated batch has nothing left to write")
        }
        XCTAssertEqual(written, 3)
        for song in [songs[0], songs[1], legacy] {
            let reference = try XCTUnwrap(song.coverArtFileName)
            XCTAssertEqual(fixture.displayed(installed.songs[song.id]), try fixture.transported(reference), song.id)
        }
        // The unrelated mirror is not this song's chosen cover, so nothing is installed for it.
        XCTAssertNil(fixture.receiver.readCoverData(named: fixture.receiver.expectedCoverFileName(for: "lost")))
        XCTAssertNil(fixture.displayed(installed.songs["lost"]))
    }

    func testLANBatchFromBeforeTheSongChangedItsCoverIsRefused() async throws {
        let fixture = try CoverFixture()
        defer { fixture.cleanup() }
        let before = try await storedSong("song", .red, in: fixture)
        let gathered = await MusicLibrary.collectPortableArtwork(
            fromSnapshotData: try fixture.snapshot([before]), assetStore: fixture.sender
        )
        let artwork = try XCTUnwrap(gathered)
        // The TV has the same song, now with another cover.
        let after = try await storedSong("song", .blue, origin: .sidecar, in: fixture)
        let installed = try fixture.install(try fixture.snapshot([after]))
        let eligible = try LibrarySnapshotSync.portableArtworkEligibleNamesFromCatalog(
            installed.catalog, assetStore: fixture.receiver
        )
        let restored = MusicLibrary.restorePortableArtwork(
            customAssets: [:], cachedAssets: artwork.cachedAssets, references: artwork.references,
            eligibleNames: eligible, assetStore: fixture.receiver
        )
        XCTAssertFalse(artwork.references.isEmpty)
        XCTAssertEqual(restored.cached, 0)
        XCTAssertNil(fixture.receiver.readCoverData(named: try XCTUnwrap(before.coverArtFileName)))
        XCTAssertNil(fixture.displayed(installed.songs["song"]))
    }

    func testStreamingInstallRefusesAnotherSongsImageUnderAChosenReference() async throws {
        let fixture = try CoverFixture()
        defer { fixture.cleanup() }
        let first = try await storedSong("first", .red, in: fixture)
        let second = try await storedSong("second", .blue, in: fixture)
        let firstReference = try XCTUnwrap(first.coverArtFileName)
        let secondReference = try XCTUnwrap(second.coverArtFileName)
        let prepared = await MusicLibrary.preparePortableSnapshotDataIncludingArtworkAssets(
            try fixture.snapshot([first, second]), assetStore: fixture.sender
        )
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: try XCTUnwrap(prepared).data) as? [String: Any]
        )
        var references = try XCTUnwrap(object["artworkCacheReferences"] as? [String: String])
        // The second song's own cover is still valid; only its reference claims the first song's image.
        references[secondReference] = try XCTUnwrap(references[firstReference])
        object["artworkCacheReferences"] = references
        let received = try fixture.install(try JSONSerialization.data(withJSONObject: object)).songs
        XCTAssertEqual(fixture.displayed(received["first"]), try fixture.transported(firstReference))
        XCTAssertNil(fixture.receiver.readCoverData(named: secondReference))
        XCTAssertNil(fixture.displayed(received["second"]))
    }

    func testChosenReferencesInstallOnlyForTheSongThatUsesThem() async throws {
        let fixture = try CoverFixture()
        defer { fixture.cleanup() }
        let first = try await storedSong("first", .red, in: fixture)
        let second = try await storedSong("second", .blue, in: fixture)
        let unchanged = try await storedSong("unchanged", .green, jpeg: true, in: fixture)
        let firstReference = try XCTUnwrap(first.coverArtFileName)
        let secondReference = try XCTUnwrap(second.coverArtFileName)
        let unchangedReference = try XCTUnwrap(unchanged.coverArtFileName)
        let red = try fixture.transported(firstReference)
        let blue = try fixture.transported(secondReference)
        let green = try fixture.transported(unchangedReference)
        XCTAssertEqual(StoredArtworkOrigin.contentID(unchangedReference), contentID(green))
        let firstMirror = fixture.receiver.expectedCoverFileName(for: "first")
        let secondMirror = fixture.receiver.expectedCoverFileName(for: "second")
        let unchangedMirror = fixture.receiver.expectedCoverFileName(for: "unchanged")
        func received(_ references: [String: Data]) -> MetadataAssetStore {
            let receiver = MetadataAssetStore(storageDirectory: fixture.root.appendingPathComponent(UUID().uuidString, isDirectory: true))
            MusicLibrary.restorePortableArtwork(
                customAssets: [:],
                cachedAssets: Dictionary(uniqueKeysWithValues: [red, blue, green].map { (contentID($0), $0) }),
                references: references.mapValues { contentID($0) },
                eligibleNames: MusicLibrary.portableArtworkEligibleNames(
                    songs: [first, second, unchanged], assetStore: receiver
                ),
                assetStore: receiver
            )
            return receiver
        }

        let valid = received([firstMirror: red, firstReference: red, secondMirror: blue, secondReference: blue])
        XCTAssertEqual(valid.readCoverData(named: firstReference), red)
        XCTAssertEqual(valid.readCoverData(named: secondReference), blue)

        let unrelated = received([firstMirror: red, firstReference: red, secondReference: red])
        XCTAssertEqual(unrelated.readCoverData(named: firstReference), red)
        XCTAssertNil(unrelated.readCoverData(named: secondReference), "Another song's cover does not vouch for it")

        let mismatched = received([firstMirror: red, firstReference: red, secondMirror: blue, secondReference: red])
        XCTAssertNil(mismatched.readCoverData(named: secondReference), "Its own song has a different image")
        XCTAssertNil(mismatched.readCoverData(named: secondMirror))

        let unclaimed = received([firstMirror: red, unchangedMirror: green])
        XCTAssertNil(unclaimed.readCoverData(named: firstReference), "A converted image needs the payload to name it")
        XCTAssertNil(unclaimed.readCoverData(named: firstMirror))
        XCTAssertEqual(unclaimed.readCoverData(named: unchangedReference), green, "An unchanged original names itself")

        let stale = received([unchangedMirror: red, unchangedReference: green])
        XCTAssertNil(stale.readCoverData(named: unchangedReference), "No song cover carries that image")
        XCTAssertNil(stale.readCoverData(named: unchangedMirror))
    }

    func testRefreshDuringATransferKeepsTheOriginal() async throws {
        let fixture = try CoverFixture()
        defer { fixture.cleanup() }
        let receiver = fixture.receiver
        for round in 0..<24 {
            let original = try fixture.image(
                UIColor(hue: CGFloat(round) / 24, saturation: 1, brightness: 0.9, alpha: 1)
            )
            let stored = await fixture.sender.storeAttributedCover(original, songID: nil, origin: .embedded)
            let reference = try XCTUnwrap(stored)
            let transport = try fixture.transported(reference)
            let transportID = contentID(transport)
            XCTAssertNotEqual(transport, original)
            let transfer = Task.detached {
                receiver.installPortableCachedArtwork(
                    transport, contentID: transportID, referenceFileNames: [], chosenReferences: [reference]
                )
            }
            let refreshed = await receiver.storeAttributedCover(original, songID: nil, origin: .embedded)
            _ = await transfer.value
            XCTAssertEqual(refreshed, reference)
            XCTAssertEqual(receiver.readCoverData(named: reference), original, "round \(round)")
        }
    }

    func testChosenReferenceKeepsReadableCoversAndRepairsMissingOnes() throws {
        let fixture = try CoverFixture()
        defer { fixture.cleanup() }
        let receiver = fixture.receiver
        let red = try fixture.image(.red, jpeg: true)
        let blue = try fixture.image(.blue, jpeg: true)
        let originalID = String(repeating: "c", count: 64)
        let chosen = "scraped-\(originalID).jpg"
        func install(_ data: Data, names: [String] = [], chosen: Set<String>) -> Bool {
            receiver.installPortableCachedArtwork(
                data, contentID: contentID(data), referenceFileNames: names, chosenReferences: chosen
            )
        }
        XCTAssertTrue(install(red, chosen: [chosen]))
        XCTAssertFalse(install(blue, chosen: [chosen]))
        XCTAssertEqual(receiver.readCoverData(named: chosen), red)
        // The pointer stays, but its image was evicted or damaged.
        let stored = receiver.artworkContentDirectoryURL.appendingPathComponent("\(contentID(red)).jpg")
        try FileManager.default.removeItem(at: stored)
        XCTAssertTrue(install(blue, chosen: [chosen]))
        XCTAssertEqual(receiver.readCoverData(named: chosen), blue)
        let damaged = receiver.artworkContentDirectoryURL.appendingPathComponent("\(contentID(blue)).jpg")
        try Data("damaged".utf8).write(to: damaged, options: .atomic)
        XCTAssertTrue(install(blue, chosen: [chosen]))
        XCTAssertEqual(receiver.readCoverData(named: chosen), blue)

        let selected = "selected-\(originalID).jpg"
        XCTAssertFalse(install(red, names: ["embedded-\(originalID).jpg"], chosen: []), "Not a cache name")
        XCTAssertFalse(install(red, chosen: [selected, "album/embedded-\(originalID).jpg", "embedded-c.jpg"]))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: receiver.artworkDirectoryURL.appendingPathComponent(selected).path
        ))
    }

    func testSharedChosenCoverAddsOneReferenceAndHonorsFiltersAndBudget() async throws {
        let fixture = try CoverFixture()
        defer { fixture.cleanup() }
        let phone = MusicSource(id: "phone", name: "Phone", type: .smb)
        let local = MusicSource(id: "local", name: "Local", type: .local)
        var songs: [Song] = []
        for index in 0..<5 {
            var song = fixture.song("track-\(index)")
            let stored = await fixture.sender.storeAttributedCover(
                try fixture.image(.red), songID: song.id, origin: .embedded
            )
            song.coverArtFileName = try XCTUnwrap(stored)
            songs.append(song)
        }
        var excluded = fixture.song("device-only")
        excluded.sourceID = local.id
        let excludedReference = await fixture.sender.storeAttributedCover(
            try fixture.image(.blue), songID: excluded.id, origin: .scraped
        )
        excluded.coverArtFileName = try XCTUnwrap(excludedReference)
        let snapshot = try fixture.snapshot(songs + [excluded])
        func artwork(budget: Int) async throws -> (assets: Int, references: [String: String]) {
            let prepared = await MusicLibrary.preparePortableSnapshotDataIncludingArtworkAssets(
                snapshot, cloudSources: [phone, local], assetStore: fixture.sender, maximumArtworkBytes: budget
            )
            let object = try XCTUnwrap(
                JSONSerialization.jsonObject(with: try XCTUnwrap(prepared).data) as? [String: Any]
            )
            return ((object["cachedArtworkAssets"] as? [String: String])?.count ?? 0,
                    object["artworkCacheReferences"] as? [String: String] ?? [:])
        }
        let full = try await artwork(budget: MusicLibrary.portableArtworkBudgetBytes)
        XCTAssertEqual(full.assets, 1)
        XCTAssertEqual(full.references.count, songs.count + 1)
        XCTAssertNotNil(full.references[try XCTUnwrap(songs[0].coverArtFileName)])
        XCTAssertNil(full.references[try XCTUnwrap(excluded.coverArtFileName)])
        let none = try await artwork(budget: 0)
        XCTAssertEqual(none.assets, 0)
        XCTAssertTrue(none.references.isEmpty)
    }

    func testChosenReferenceNeedsAnEligibleSongCoverAndVerifiedBytes() throws {
        let fixture = try CoverFixture()
        defer { fixture.cleanup() }
        let receiver = fixture.receiver
        let data = try fixture.image(.red, jpeg: true)
        let hash = try XCTUnwrap(fixture.sender.storeCustomArtworkSync(data))
        let mirror = receiver.expectedCoverFileName(for: "song")
        let album = "album/" + receiver.expectedCoverFileName(for: "album_album")
        let originalID = String(repeating: "a", count: 64)
        let chosen = "embedded-\(originalID).jpg"
        let rejected = ["selected-\(originalID).jpg", "embedded-\(originalID).png", "embedded-../\(originalID).jpg"]
        var references = [mirror: hash, album: hash, chosen: hash]
        for name in rejected { references[name] = hash }
        var song = fixture.song("song")
        song.coverArtFileName = chosen
        var albumTrack = fixture.song("album-track")
        albumTrack.albumID = "album"
        func restore(_ bytes: Data, songs: [Song]) {
            MusicLibrary.restorePortableArtwork(
                customAssets: [:], cachedAssets: [hash: bytes], references: references,
                eligibleNames: MusicLibrary.portableArtworkEligibleNames(songs: songs, assetStore: receiver),
                assetStore: receiver
            )
        }
        restore(data, songs: [])
        XCTAssertNil(receiver.readCoverData(named: chosen))
        restore(data, songs: [albumTrack])
        XCTAssertEqual(receiver.readCoverData(named: album), data)
        XCTAssertNil(receiver.readCoverData(named: chosen), "An album cover does not vouch for a song's reference")
        restore(try fixture.image(.blue, jpeg: true), songs: [song])
        XCTAssertNil(receiver.readCoverData(named: chosen), "Bytes that do not match their hash are refused")
        restore(data, songs: [song])
        XCTAssertEqual(receiver.readCoverData(named: chosen), data)
        for name in rejected {
            XCTAssertFalse(FileManager.default.fileExists(
                atPath: receiver.artworkDirectoryURL.appendingPathComponent(name).path
            ), name)
        }
    }

    func testTransferKeepsAnOriginalTheReceiverAlreadyHas() async throws {
        let fixture = try CoverFixture()
        defer { fixture.cleanup() }
        let original = try fixture.image(.red)
        var song = fixture.song("song")
        let stored = await fixture.sender.storeAttributedCover(original, songID: song.id, origin: .sidecar)
        song.coverArtFileName = try XCTUnwrap(stored)
        // The same image under an origin the TV has not stored it as.
        let embedded = try await storedSong("embedded", .red, in: fixture)
        _ = await fixture.receiver.storeAttributedCover(original, songID: song.id, origin: .sidecar)
        let prepared = await MusicLibrary.preparePortableSnapshotDataIncludingArtworkAssets(
            try fixture.snapshot([song, embedded]), assetStore: fixture.sender
        )
        let received = try fixture.install(try XCTUnwrap(prepared).data).songs
        XCTAssertNotEqual(try fixture.transported(try XCTUnwrap(stored)), original)
        XCTAssertEqual(fixture.displayed(received[song.id]), original)
        XCTAssertEqual(fixture.displayed(received[embedded.id]), original)
        let mirror = fixture.receiver.expectedCoverFileName(for: song.id)
        XCTAssertEqual(fixture.receiver.readCoverData(named: mirror), original, "The song's own copy is not downgraded")
    }

    // MARK: - Many originals sharing one transport image

    /// One picture exported with each track's own metadata: every file is a different original, and all of them
    /// convert to the same transport image.
    private func taggedPNGs(_ count: Int, commentBytes: Int, in fixture: CoverFixture) throws -> [Data] {
        func bigEndian(_ value: UInt32) -> Data {
            Data([UInt8(value >> 24), UInt8(value >> 16 & 0xFF), UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)])
        }
        func textChunk(_ keyword: String, _ text: String) -> Data {
            var body = Data("tEXt".utf8)
            body.append(Data(keyword.utf8))
            body.append(0)
            body.append(Data(text.utf8))
            var checksum = UInt32.max
            for byte in body {
                checksum ^= UInt32(byte)
                for _ in 0..<8 {
                    let carry = (checksum & 1) == 1
                    checksum >>= 1
                    if carry { checksum ^= 0xEDB8_8320 }
                }
            }
            var chunk = bigEndian(UInt32(body.count - 4))
            chunk.append(body)
            chunk.append(bigEndian(~checksum))
            return chunk
        }
        let picture = try fixture.image(.red)
        let endChunk = Data(picture.suffix(12))
        var shared = Data(picture.dropLast(12))
        shared.append(textChunk("Comment", String(repeating: ".", count: commentBytes)))
        return (0..<count).map { index in
            var file = shared
            file.append(textChunk("Title", "Track \(index)"))
            file.append(endChunk)
            return file
        }
    }

    private struct SharedCoverTransfer {
        let receiver: MetadataAssetStore
        let eligibleCount: Int
        let written: [Int]
        let install: Duration
        let repeated: Duration
    }

    /// Installs one image for a song per reference, then receives the same payload again.
    private func transferSharedCover(
        _ transport: Data, chosenReferences: [String], in fixture: CoverFixture
    ) -> SharedCoverTransfer {
        let receiver = MetadataAssetStore(storageDirectory: fixture.root.appendingPathComponent(UUID().uuidString, isDirectory: true))
        let transportID = contentID(transport)
        var songs: [Song] = []
        var references: [String: String] = [:]
        for (index, reference) in chosenReferences.enumerated() {
            var song = fixture.song("track-\(index)")
            song.coverArtFileName = reference
            songs.append(song)
            references[receiver.expectedCoverFileName(for: song.id)] = transportID
            references[reference] = transportID
        }
        let eligible = MusicLibrary.portableArtworkEligibleNames(songs: songs, assetStore: receiver)
        var written: [Int] = []
        func restore() -> Duration {
            ContinuousClock().measure {
                written.append(MusicLibrary.restorePortableArtwork(
                    customAssets: [:], cachedAssets: [transportID: transport], references: references,
                    eligibleNames: eligible, assetStore: receiver
                ).cached)
            }
        }
        let install = restore()
        let repeated = min(restore(), restore())
        return SharedCoverTransfer(receiver: receiver, eligibleCount: eligible.count, written: written, install: install, repeated: repeated)
    }

    /// The baseline installs as many songs from one shared original, so only the number of originals differs. Trying
    /// each song against every original takes hundreds of comparisons per song here, far beyond the allowed factor.
    func testManyOriginalsSharingOneTransportImageInstallWithoutComparingEveryPair() throws {
        let fixture = try CoverFixture()
        defer { fixture.cleanup() }
        let originals = try taggedPNGs(800, commentBytes: 16, in: fixture)
        let transport = try XCTUnwrap(LibraryArtworkImageProcessor.process(originals[0]))
        XCTAssertEqual(LibraryArtworkImageProcessor.process(try XCTUnwrap(originals.last)), transport)
        let references = originals.map { "embedded-\(contentID($0)).jpg" }
        XCTAssertEqual(Set(references).count, originals.count)

        let shared = transferSharedCover(
            transport, chosenReferences: Array(repeating: references[0], count: references.count), in: fixture
        )
        let distinct = transferSharedCover(transport, chosenReferences: references, in: fixture)
        XCTAssertEqual(shared.written, [1, 0, 0])
        XCTAssertEqual(distinct.written, [1, 0, 0], "A repeated transfer has nothing left to write")
        XCTAssertEqual(distinct.eligibleCount, shared.eligibleCount, "One entry per song, however many originals")
        for (index, reference) in references.enumerated() {
            let mirror = distinct.receiver.expectedCoverFileName(for: "track-\(index)")
            XCTAssertEqual(distinct.receiver.readCoverData(named: reference), transport, reference)
            XCTAssertEqual(distinct.receiver.readCoverData(named: mirror), transport, mirror)
        }
        XCTAssertLessThan(distinct.install, shared.install * 8)
        XCTAssertLessThan(distinct.repeated, shared.repeated * 8)
    }

    func testSharedTransportImageStillNeedsEachSongsOwnCoverAndReference() throws {
        let fixture = try CoverFixture()
        defer { fixture.cleanup() }
        let receiver = fixture.receiver
        let originals = try taggedPNGs(4, commentBytes: 16, in: fixture)
        let transport = try XCTUnwrap(LibraryArtworkImageProcessor.process(originals[0]))
        let transportID = contentID(transport)
        let chosen = originals.map { "embedded-\(contentID($0)).jpg" }
        let mirrors = chosen.indices.map { receiver.expectedCoverFileName(for: "track-\($0)") }
        let songs = chosen.enumerated().map { index, reference in
            var song = fixture.song("track-\(index)")
            song.coverArtFileName = reference
            return song
        }
        // The payload lacks the first song's cover and the second song's reference.
        var references: [String: String] = [:]
        for name in mirrors.dropFirst() { references[name] = transportID }
        for index in [0, 2, 3] { references[chosen[index]] = transportID }
        MusicLibrary.restorePortableArtwork(
            customAssets: [:], cachedAssets: [transportID: transport], references: references,
            eligibleNames: MusicLibrary.portableArtworkEligibleNames(songs: songs, assetStore: receiver),
            assetStore: receiver
        )
        for index in [0, 1] {
            XCTAssertNil(receiver.readCoverData(named: chosen[index]), "track-\(index)")
            XCTAssertNil(receiver.readCoverData(named: mirrors[index]), "track-\(index)")
        }
        for index in [2, 3] {
            XCTAssertEqual(receiver.readCoverData(named: chosen[index]), transport, "track-\(index)")
            XCTAssertEqual(receiver.readCoverData(named: mirrors[index]), transport, "track-\(index)")
        }
    }

    func testRepeatedTransferKeepsManyOriginalsAndReadsEachMirrorOnce() throws {
        let fixture = try CoverFixture()
        defer { fixture.cleanup() }
        let receiver = fixture.receiver
        let originals = try taggedPNGs(240, commentBytes: 64 * 1024, in: fixture)
        let transport = try XCTUnwrap(LibraryArtworkImageProcessor.process(originals[0]))
        XCTAssertEqual(LibraryArtworkImageProcessor.process(try XCTUnwrap(originals.last)), transport)
        let transportID = contentID(transport)
        var songs: [Song] = []
        var mirrors: [String] = []
        var chosen: [String] = []
        var references: [String: String] = [:]
        // The TV already read every original from the music files.
        for (index, original) in originals.enumerated() {
            var song = fixture.song("track-\(index)")
            receiver.storeCoverSync(original, for: song.id)
            let reference = try XCTUnwrap(receiver.linkCoverContentIfPresent(contentID(original), forSongID: song.id, origin: .embedded))
            let mirror = receiver.expectedCoverFileName(for: song.id)
            song.coverArtFileName = reference
            songs.append(song)
            mirrors.append(mirror)
            chosen.append(reference)
            references[mirror] = transportID
            references[reference] = transportID
        }
        let eligible = MusicLibrary.portableArtworkEligibleNames(songs: songs, assetStore: receiver)
        func restore() -> Int {
            MusicLibrary.restorePortableArtwork(
                customAssets: [:], cachedAssets: [transportID: transport], references: references,
                eligibleNames: eligible, assetStore: receiver
            ).cached
        }
        XCTAssertEqual(restore(), 0)
        XCTAssertEqual(restore(), 0)
        for (index, original) in originals.enumerated() {
            XCTAssertEqual(receiver.readCoverData(named: chosen[index]), original, "track-\(index)")
            XCTAssertEqual(receiver.readCoverData(named: mirrors[index]), original, "track-\(index)")
        }

        // Hashing a mirror once costs less than the check its chosen file gets; hashing it per original does not.
        func fastestInstall(_ names: [String]) -> Duration {
            let clock = ContinuousClock()
            let runs = (0..<3).map { _ in
                clock.measure {
                    XCTAssertFalse(receiver.installPortableCachedArtwork(
                        transport, contentID: transportID, referenceFileNames: names, chosenReferences: Set(chosen)
                    ))
                }
            }
            return runs.min() ?? .zero
        }
        let chosenOnly = fastestInstall([])
        XCTAssertLessThan(fastestInstall(mirrors), chosenOnly * 6)

        // A mirror that is not one of the originals is still replaced, and only that one.
        receiver.storeCoverSync(try fixture.image(.blue), for: songs[0].id)
        XCTAssertEqual(restore(), 1)
        XCTAssertEqual(receiver.readCoverData(named: mirrors[0]), transport)
        XCTAssertEqual(receiver.readCoverData(named: chosen[0]), originals[0])
        XCTAssertEqual(receiver.readCoverData(named: mirrors[1]), originals[1])
    }

    // MARK: - Eligibility shared by LAN batches

    /// The timed batch reaches the reference check but installs nothing, so only matching is timed. The libraries differ
    /// 100,000-fold in size; the time for the two names the batch carries must not follow.
    func testSmallBatchDoesNotGoThroughALargeLibrary() throws {
        let fixture = try CoverFixture()
        defer { fixture.cleanup() }
        let transport = try fixture.image(.red, jpeg: true)
        let transportID = contentID(transport)
        let mirror = fixture.receiver.expectedCoverFileName(for: "wanted")
        let chosen = "embedded-\(String(repeating: "a", count: 64)).jpg"
        var song = fixture.song("wanted")
        song.coverArtFileName = chosen
        var small = PortableCoverEligibility()
        small.admitCovers(of: song)
        var large = small
        for index in 0..<100_000 {
            song.id = "other-\(index)"
            large.admitCovers(of: song)
        }
        XCTAssertEqual(large.count, 100_001)
        func restore(naming reference: String, _ eligible: PortableCoverEligibility) -> Int {
            MusicLibrary.restorePortableArtwork(
                customAssets: [:], cachedAssets: [transportID: transport],
                references: [mirror: transportID, reference: transportID], eligibleNames: eligible, assetStore: fixture.receiver
            ).cached
        }
        func fastest(_ eligible: PortableCoverEligibility) -> Duration {
            (0..<5).map { _ in
                ContinuousClock().measure { for _ in 0..<100 { XCTAssertEqual(restore(naming: "other.jpg", eligible), 0) } }
            }.min() ?? .zero
        }
        XCTAssertLessThan(fastest(large), fastest(small) * 10)
        XCTAssertEqual(restore(naming: chosen, large), 1)
        XCTAssertEqual(fixture.receiver.readCoverData(named: chosen), transport)
    }

    func testWholeSnapshotAndCatalogAdmitTheSameCovers() throws {
        let fixture = try CoverFixture()
        defer { fixture.cleanup() }
        let receiver = fixture.receiver
        let transport = try fixture.image(.red, jpeg: true)
        let transportID = contentID(transport)
        let unchanged = "embedded-\(transportID).jpg"
        let converted = "scraped-\(String(repeating: "b", count: 64)).jpg"
        let unnamed = "sidecar-\(String(repeating: "c", count: 64)).jpg"
        var songs = (0..<4).map { fixture.song("track-\($0)") }
        for index in songs.indices { (songs[index].albumTitle, songs[index].artistName) = ("Album", "Artist") }
        for (index, reference) in [unchanged, converted, unnamed].enumerated() { songs[index].coverArtFileName = reference }
        let installed = try fixture.install(try fixture.snapshot(songs))
        let streamed = try LibrarySnapshotSync.portableArtworkEligibleNamesFromCatalog(installed.catalog, assetStore: receiver)
        XCTAssertEqual(streamed, MusicLibrary.portableArtworkEligibleNames(songs: Array(installed.songs.values), assetStore: receiver))
        let mirrors = songs.map { receiver.expectedCoverFileName(for: $0.id) }
        let albumID = try XCTUnwrap(installed.songs["track-0"]?.albumID)
        let album = "album/" + receiver.expectedCoverFileName(for: "album_\(albumID)")
        // A song's cover name does not count as an artist's.
        let names = mirrors + [album, "artist/" + mirrors[3], converted]
        MusicLibrary.restorePortableArtwork(
            customAssets: [:], cachedAssets: [transportID: transport],
            references: Dictionary(uniqueKeysWithValues: names.map { ($0, transportID) }), eligibleNames: streamed, assetStore: receiver
        )
        let stored = Set((names + [unchanged, unnamed]).filter { receiver.readCoverData(named: $0) == transport })
        XCTAssertEqual(stored, [mirrors[0], mirrors[1], mirrors[3], album, unchanged, converted])
    }

    func testFailedOrCancelledEligibilityReadIsNotRemembered() async throws {
        let fixture = try CoverFixture()
        let defaultsName = "TVSnapshotInstallReadTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let sources = SourcesStore(storageDirectoryURL: fixture.root)
        try sources.addDurably(MusicSource(id: "phone", name: "Phone", type: .local))
        let library = MusicLibrary(storageDirectory: fixture.root)
        library.addSongs((0..<3).map { fixture.song("song-\($0)") })
        await library.waitForCatalogMirror()
        let store = TVStore(sourcesStore: sources, library: library, defaults: defaults,
                            sessionStore: PlaybackSessionStore(url: fixture.root.appendingPathComponent("session.json")))
        let catalog = try XCTUnwrap(library.catalogHost?.mirror.caughtUpCatalog)
        let image = try fixture.image(.red, jpeg: true)
        let batch = LANArtworkBatch(cachedAssets: [contentID(image): image], references: ["unrelated.jpg": contentID(image)])
        // One undecodable row: the read fails after other songs were already seen.
        try execute("UPDATE song SET fileFormat = 'not-a-format' WHERE id = 'song-2'", at: catalog.path)
        let failed = await store.applyLANStage(.artwork(batch, index: 1, count: 1), requestSerial: 1)
        XCTAssertFalse(failed, "The phone has to send this batch again")
        XCTAssertNil(store.lanArtworkEligibility.names)
        try execute("UPDATE song SET fileFormat = (SELECT fileFormat FROM song WHERE id = 'song-0') WHERE id = 'song-2'", at: catalog.path)
        let cancelled = Task { await store.eligibleLANArtworkNames() }
        cancelled.cancel()
        let abandoned = await cancelled.value
        XCTAssertNil(abandoned)
        XCTAssertNil(store.lanArtworkEligibility.names)
        let read = await store.eligibleLANArtworkNames()
        XCTAssertEqual(read, try LibrarySnapshotSync.portableArtworkEligibleNamesFromCatalog(catalog))
        XCTAssertGreaterThanOrEqual(read?.count ?? 0, 3)
        // Later batches do not read the catalog again.
        library.catalogHost?.mirror.holdUnreadableForTesting(true)
        let later = await store.applyLANStage(.artwork(batch, index: 1, count: 1), requestSerial: 2)
        library.catalogHost?.mirror.holdUnreadableForTesting(false)
        XCTAssertTrue(later)
    }

    // MARK: - Prepared uploads from earlier cover rules

    private final class QuestionCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0

        func next() -> Int {
            lock.lock()
            defer { lock.unlock() }
            count += 1
            return count
        }
    }

    func testCheckpointFromEarlierCoverRulesIsPreparedFromTheStart() async throws {
        let fixture = try CoverFixture()
        defer { fixture.cleanup() }
        var songs: [Song] = []
        for (index, color) in [UIColor.red, .green, .blue, .orange].enumerated() {
            songs.append(try await storedSong("track-\(index)", color, in: fixture))
        }
        let snapshot = try fixture.snapshot(songs)
        let sender = fixture.sender
        let budget = MusicLibrary.portableArtworkBudgetBytes
        let store = PortableSnapshotPreparationStore(
            directory: fixture.root.appendingPathComponent("preparation", isDirectory: true), exportIdentity: "export"
        )
        let outputURL = fixture.root.appendingPathComponent("payload.json")
        func prepare(stoppingAt question: Int? = nil) async throws
            -> (outcome: PortableSnapshotPreparationRun.Outcome, timing: PortableSnapshotPreparationRun.Timing) {
            let questions = QuestionCounter()
            let result = await PortableSnapshotPreparationRun.prepare(
                data: snapshot, cloudSources: nil, excludedSourceIDs: [], assetStore: sender,
                maximumArtworkBytes: budget, limits: .standard, pageSize: 2,
                resumable: PortableSnapshotPreparationRun.Resumable(
                    store: store, shouldStop: { _, _ in questions.next() == question ? "test" : nil }, outputURL: outputURL
                )
            )
            return try XCTUnwrap(result)
        }
        /// Two pages and the end of the first pass, then one page of covers.
        func stopHalfwayThroughTheCovers() async throws -> PortableSnapshotPreparationStore.Header {
            try store.reset()
            let stopped = try await prepare(stoppingAt: 5)
            guard case .stopped(_, let saved) = stopped.outcome else {
                XCTFail("The preparation did not stop")
                throw CancellationError()
            }
            XCTAssertTrue(saved)
            XCTAssertEqual(stopped.timing.pass, 2)
            XCTAssertEqual(stopped.timing.songsRead, 2)
            return try JSONDecoder().decode(
                PortableSnapshotPreparationStore.Header.self,
                from: Data(contentsOf: store.directory.appendingPathComponent("checkpoint.json"))
            )
        }
        func identity(rules: String) throws -> String {
            let collector = PortableArtworkCollector(assetStore: sender, maximumRawBytes: 0, maximumEncodedBytes: 0)
            return try store.exportIdentity + "|" + PortableSnapshotPreparationRun.digest(
                rules: rules, cloudSources: nil, excludedSourceIDs: [], maximumArtworkBytes: budget,
                limits: .standard, pageSize: 2, configuration: collector.artistConfiguration,
                unknownArtist: collector.unknownArtistName,
                songArrayByteCount: TopLevelJSONArrayReader(data: snapshot, key: "songs").arrayRange.count,
                artworkOverridesDigest: PortableSnapshotPreparationRun.artworkOverridesDigest(
                    nil, encoder: PortableSnapshotPreparationRun.encoder()
                )
            )
        }
        func finishedData(_ outcome: PortableSnapshotPreparationRun.Outcome) throws -> Data {
            guard case .finished(let transfer) = outcome else {
                XCTFail("The preparation did not finish")
                throw CancellationError()
            }
            return try XCTUnwrap(transfer).data
        }
        let whole = await MusicLibrary.preparePortableSnapshotPageByPage(
            snapshot, cloudSources: nil, excludedSourceIDs: [], assetStore: sender,
            maximumArtworkBytes: budget, limits: .standard, pageSize: 2
        )
        let expected = try XCTUnwrap(whole).data

        let current = try await stopHalfwayThroughTheCovers()
        XCTAssertEqual(current.identity, try identity(rules: "v6"))
        let resumed = try await prepare()
        XCTAssertEqual(resumed.timing.resumedFrom?.pass, 2)
        XCTAssertEqual(try finishedData(resumed.outcome), expected)

        for rules in ["v4", "v5"] {
            var older = try await stopHalfwayThroughTheCovers()
            older.identity = try identity(rules: rules)
            try store.commit(older)
            let rebuilt = try await prepare()
            XCTAssertNil(rebuilt.timing.resumedFrom?.pass, rules)
            XCTAssertEqual(try finishedData(rebuilt.outcome), expected, rules)
        }
    }

    private nonisolated static func finishedRun(
        _ snapshot: Data, assetStore: MetadataAssetStore, resumable: PortableSnapshotPreparationRun.Resumable
    ) async -> (artworkBytes: Int, summary: PortableSnapshotPreparationRun.FinishSummary)? {
        guard let run = PortableSnapshotPreparationRun(
            data: snapshot, cloudSources: nil, excludedSourceIDs: [], assetStore: assetStore,
            maximumArtworkBytes: MusicLibrary.portableArtworkBudgetBytes, limits: .standard, pageSize: 2,
            resumable: resumable
        ), case .finished(let transfer?) = await run.run(), let summary = run.finishSummary else { return nil }
        return (transfer.artworkBytes, summary)
    }

    func testKeptPayloadWithoutChosenCoversIsNotReused() async throws {
        let fixture = try CoverFixture()
        defer { fixture.cleanup() }
        let snapshot = try fixture.snapshot([try await storedSong("song", .red, in: fixture)])
        let payloadURL = fixture.root.appendingPathComponent("payload.json")
        let finished = await Self.finishedRun(
            snapshot, assetStore: fixture.sender,
            resumable: .init(
                store: PortableSnapshotPreparationStore(
                    directory: fixture.root.appendingPathComponent("preparation", isDirectory: true),
                    exportIdentity: "export"
                ),
                shouldStop: { _, _ in nil }, outputURL: payloadURL
            )
        )
        let kept = try XCTUnwrap(finished)
        let payload = try Data(contentsOf: payloadURL)
        let head = try PortableSnapshotPreparationRun.decoder().decode(
            MusicLibrary.Snapshot.self,
            from: TopLevelJSONArrayReader(data: snapshot, key: "songs").objectWithEmptyArray()
        )
        func splice(_ summary: PortableSnapshotPreparationRun.FinishSummary) -> Data? {
            PortableSnapshotPreparationRun.spliceFreshSmallStateOntoPreparedPayload(
                at: payloadURL, summary: summary, artworkBytes: kept.artworkBytes,
                freshSmallState: .init(headSnapshot: head, artworkOverridesDigest: summary.artworkOverridesDigest),
                cloudSources: nil, excludedSourceIDs: [], maximumArtworkBytes: MusicLibrary.portableArtworkBudgetBytes
            )
        }
        // A summary saved before chosen covers travelled has no such key.
        var saved = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(kept.summary)) as? [String: Any]
        )
        XCTAssertNotNil(saved.removeValue(forKey: "carriesChosenCovers"))
        let older = try JSONDecoder().decode(
            PortableSnapshotPreparationRun.FinishSummary.self, from: JSONSerialization.data(withJSONObject: saved)
        )
        XCTAssertNil(splice(older))
        XCTAssertEqual(try Data(contentsOf: payloadURL), payload, "A refused payload stays as it was")
        XCTAssertEqual(splice(kept.summary), payload)
    }

    #if DEBUG
    func testPagedCoverCollectionMatchesTheWholeSnapshotReference() async throws {
        let fixture = try CoverFixture()
        defer { fixture.cleanup() }
        var songs: [Song] = []
        for (index, origin) in StoredArtworkOrigin.allCases.enumerated() {
            for state in ["current", "stale", "lost"] {
                var song = fixture.song("\(origin.rawValue)-\(state)")
                let color = UIColor(hue: CGFloat(index) / 4, saturation: 1, brightness: state == "lost" ? 0.4 : 0.9, alpha: 1)
                let stored = await fixture.sender.storeAttributedCover(
                    try fixture.image(color), songID: song.id, origin: origin
                )
                let reference = try XCTUnwrap(stored)
                song.coverArtFileName = reference
                if state != "current" { fixture.sender.storeCoverSync(try fixture.image(.white), for: song.id) }
                if state == "lost", origin != .selected {
                    try FileManager.default.removeItem(
                        at: fixture.sender.artworkDirectoryURL.appendingPathComponent(reference)
                    )
                }
                songs.append(song)
            }
        }
        var legacy = fixture.song("legacy")
        fixture.sender.storeCoverSync(try fixture.image(.gray), for: legacy.id)
        legacy.coverArtFileName = fixture.sender.expectedCoverFileName(for: legacy.id)
        songs.append(legacy)
        let snapshot = try fixture.snapshot(songs)
        let expectedCollection = await MusicLibrary.collectPortableArtworkReference(
            fromSnapshotData: snapshot, assetStore: fixture.sender
        )
        let expected = try XCTUnwrap(expectedCollection)
        let pagedCollection = await MusicLibrary.collectPortableArtwork(
            fromSnapshotData: snapshot, assetStore: fixture.sender, pageSize: 2
        )
        let paged = try XCTUnwrap(pagedCollection)
        XCTAssertEqual(paged.references, expected.references)
        XCTAssertEqual(paged.cachedAssets, expected.cachedAssets)
        XCTAssertEqual(paged.customAssets, expected.customAssets)
        XCTAssertEqual(paged.coverContentSongIDs, expected.coverContentSongIDs)
        XCTAssertEqual(paged.rawBytes, expected.rawBytes)
    }
    #endif

    private func execute(_ sql: String, at path: String) throws {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            throw CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: path])
        }
        sqlite3_busy_timeout(db, 5_000)
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK, String(cString: sqlite3_errmsg(db)))
        XCTAssertEqual(sqlite3_changes(db), 1)
    }
}
#endif
