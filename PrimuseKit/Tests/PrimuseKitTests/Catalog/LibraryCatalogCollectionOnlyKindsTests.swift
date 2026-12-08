import Foundation
import GRDB
import Testing
@testable import PrimuseKit

/// 「仅歌单」的歌不进分组指纹:它们变了只改那几行(类别与派生),不整库重建;1.15.1 及以前把它们算进指纹的目录
/// 升级后照认,不为这个重建一遍。
@Suite("Collection-only songs without a full regroup", .serialized)
struct LibraryCatalogCollectionOnlyKindsTests {
    static let unknownArtist = "Unknown Artist"

    private static func song(_ id: String, album: String, artist: String, source: String = "nav") -> Song {
        var song = Song(
            id: id, title: "T \(id)", albumTitle: album, artistName: artist, duration: 100,
            fileFormat: .flac, filePath: "/\(source)/\(album)/\(id).flac", sourceID: source,
            dateAdded: Date(timeIntervalSince1970: 1_700_000_000)
        )
        LibraryGroupingReference.fillDerivedIDs(&song, unknownArtist: unknownArtist)
        return song
    }

    private static func configuration(collectionOnly: Set<String>) -> LibraryGroupingConfiguration {
        var classification = SpokenWordClassificationInputs.empty
        classification.collectionOnlySongIDs = collectionOnly
        return LibraryGroupingConfiguration(unknownArtist: unknownArtist, classification: classification)
    }

    private static func storedFingerprint(_ catalog: LibraryCatalog) throws -> String? {
        try catalog.pool.read { db in try LibraryCatalog.metaValue(LibraryCatalog.MetaKey.groupingFingerprint, in: db) }
    }

    @Test("Releasing and re-admitting collection-only songs changes only their rows, never the whole library")
    func membershipChangesAreIncremental() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        try catalog.setGroupingConfiguration(Self.configuration(collectionOnly: []))
        let starred = Self.song("star-1", album: "Starred Only", artist: "Ada")
        try catalog.apply(upserts: [
            Self.song("lib-1", album: "Blue", artist: "Ada"),
            Self.song("lib-2", album: "Blue", artist: "Ada"),
            starred,
        ])
        let generation = try catalog.groupingGeneration()
        let fingerprint = try Self.storedFingerprint(catalog)
        #expect(try catalog.songCount(.visibleMusic) == 3)

        // 登记成仅歌单:这一行换类别,它的专辑从可见专辑里消失;不整库重建,指纹不变。
        try catalog.setGroupingConfiguration(Self.configuration(collectionOnly: ["star-1"]))
        #expect(try catalog.contentKind(songID: "star-1") == .collectionOnly)
        #expect(try catalog.contentKind(songID: "lib-1") == .music)
        #expect(try catalog.songCount(.visibleMusic) == 2)
        #expect(try catalog.visibleAlbum(id: starred.albumID ?? "") == nil)
        #expect(try catalog.groupingGeneration() == generation)
        #expect(try Self.storedFingerprint(catalog) == fingerprint)
        #expect(try catalog.groupingNeedsRebuild == false)

        // 放掉(同步时放掉又加回):再换回来,同样只改那一行。
        try catalog.setGroupingConfiguration(Self.configuration(collectionOnly: []))
        #expect(try catalog.contentKind(songID: "star-1") == .music)
        #expect(try catalog.songCount(.visibleMusic) == 3)
        #expect(try catalog.visibleAlbum(id: starred.albumID ?? "") != nil)
        #expect(try catalog.groupingGeneration() == generation)

        // 先登记、后入库(仅歌单的歌加进来时的先后):新行直接就是仅歌单。
        let adopted = Self.configuration(collectionOnly: ["star-2"])
        #expect(try catalog.adoptGroupingConfigurationIfCurrent(adopted))
        try catalog.apply(upserts: [Self.song("star-2", album: "Starred Too", artist: "Bo")])
        #expect(try catalog.contentKind(songID: "star-2") == .collectionOnly)
        // 没有要改的行时什么也不写。
        #expect(try catalog.reconcileCollectionOnlyKinds() == nil)
        #expect(try catalog.groupingGeneration() == generation)
    }

    @Test("A catalog grouped with the old fingerprint (collection-only ids included) is adopted without a regroup")
    func legacyFingerprintIsAdopted() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        let old = Self.configuration(collectionOnly: ["star-1"])
        try catalog.setGroupingConfiguration(old)
        try catalog.apply(upserts: [
            Self.song("lib-1", album: "Blue", artist: "Ada"),
            Self.song("star-1", album: "Starred Only", artist: "Ada"),
            Self.song("star-2", album: "Starred Too", artist: "Bo"),
        ])
        #expect(try catalog.contentKind(songID: "star-1") == .collectionOnly)
        // 装成 1.15.1 建的目录:meta 里记的是把仅歌单 id 算进去的旧指纹。
        try catalog.pool.write { db in
            try LibraryCatalog.setMeta(
                LibraryCatalog.MetaKey.groupingFingerprint,
                old.legacyFingerprint(collectionOnlySongIDs: ["star-1"]), in: db
            )
        }
        let generation = try catalog.groupingGeneration()

        // 升级后仅歌单的歌已经换了一批(收藏又同步过):按目录里现在是仅歌单的那几行认出旧指纹,只改变了的行。
        let current = Self.configuration(collectionOnly: ["star-2"])
        #expect(try catalog.adoptGroupingConfigurationIfCurrent(current))
        #expect(try Self.storedFingerprint(catalog) == current.fingerprint)
        let changed = try #require(try catalog.reconcileCollectionOnlyKinds())
        #expect(changed.updatedRowids.count == 2)
        #expect(try catalog.contentKind(songID: "star-1") == .music)
        #expect(try catalog.contentKind(songID: "star-2") == .collectionOnly)
        #expect(try catalog.groupingGeneration() == generation)

        // 别的分组输入真的变了(艺人分隔符)时照旧整库重建。
        var artistChange = current
        artistChange.artistNames.separators = [";"]
        #expect(try catalog.adoptGroupingConfigurationIfCurrent(artistChange) == false)
        try catalog.setGroupingConfiguration(artistChange)
        #expect(try catalog.groupingGeneration() == generation + 1)
        #expect(try catalog.contentKind(songID: "star-2") == .collectionOnly)
    }

    @Test("Without collection-only songs the new fingerprint equals the old one, so nothing is migrated")
    func fingerprintUnchangedWithoutCollectionOnlySongs() {
        let configuration = Self.configuration(collectionOnly: [])
        #expect(configuration.fingerprint == configuration.legacyFingerprint(collectionOnlySongIDs: []))
        let withSongs = Self.configuration(collectionOnly: ["a", "b"])
        #expect(withSongs.fingerprint == configuration.fingerprint)
        #expect(withSongs.legacyFingerprint(collectionOnlySongIDs: ["a", "b"]) != withSongs.fingerprint)
    }
}
