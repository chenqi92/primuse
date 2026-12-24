import Foundation
import Testing
@testable import PrimuseKit

/// 只读封面那一列得到的，与逐首取出来再挑的相同。
@Suite("Library catalog cover references", .serialized)
struct LibraryCatalogCoverReferencesTests {
    @Test("Local cover names match a walk over whole songs", arguments: [UInt64(3), 17])
    func references(seed: UInt64) throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        var rng = CatalogTestRandom(seed: seed)
        var songs = (0..<500).map { CatalogSongFactory.randomSong(&rng, index: $0, exotic: false) }
        for index in songs.indices {
            switch index % 10 {
            case 0: songs[index].coverArtFileName = nil
            case 1: songs[index].coverArtFileName = ""
            case 2: songs[index].coverArtFileName = "/server/covers/\(index).jpg"
            case 3: songs[index].coverArtFileName = "https://host/\(index).jpg"
            case 4: songs[index].coverArtFileName = "shared.jpg"
            default: songs[index].coverArtFileName = "own-\(index).jpg"
            }
            if index % 9 == 0 { songs[index].filePath = "Radio/\(index).\(["strm", "STRM", "strm/", "strm.flac"][index % 4])" }
            if index % 13 == 0 {
                songs[index].cueSheetPath = "album.cue"
                songs[index].cueStartTime = 12
            }
        }
        try catalog.apply(upserts: songs)
        try catalog.setSourceEnabled(false, sourceID: "src-nas")

        func isLocal(_ song: Song) -> Bool { song.coverArtFileName.map { !$0.isEmpty && !$0.contains("/") } ?? false }
        var stored: [Song] = []
        try catalog.forEachSong(.everything) { _, song in stored.append(song); return true }
        #expect(stored.count == 500)
        #expect(try catalog.localCoverReferences() == Set(stored.filter(isLocal).compactMap(\.coverArtFileName)))
        #expect(stored.contains { $0.isStreamDescriptor && isLocal($0) } && stored.contains { $0.isCueTrack && isLocal($0) })
        for sources: Set<String> in [[], ["src-nas"], ["src-webdav", "src-smb", "not-in-the-library"]] {
            let expected = stored.filter { isLocal($0) && (sources.contains($0.sourceID) || $0.isCueTrack || $0.isStreamDescriptor) }
            #expect(!expected.isEmpty)
            #expect(try catalog.localCoverReferences(ofSources: sources) == Set(expected.compactMap(\.coverArtFileName)), "\(sources)")
        }
    }
}
