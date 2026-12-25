import Foundation
import Testing
@testable import PrimuseKit

@Suite("Wave C3 catalog memory discipline", .serialized)
struct WaveC3CatalogMemoryTests {
    @Test("CP-01: visibleCarPlayFolderPlayOrder sorts by disc, track, title and respects cancellation")
    func carPlayFolderPlayOrder() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        let songs = [
            Song(id: "s-d2-t1", title: "B Track", albumTitle: "Alb", artistName: "Art",
                 trackNumber: 1, discNumber: 2, duration: 180, fileFormat: .flac,
                 filePath: "/Music/FolderA/d2t1.flac", sourceID: "src-1"),
            Song(id: "s-d1-t2", title: "Alpha", albumTitle: "Alb", artistName: "Art",
                 trackNumber: 2, discNumber: 1, duration: 180, fileFormat: .flac,
                 filePath: "/Music/FolderA/d1t2.flac", sourceID: "src-1"),
            Song(id: "s-d1-t1-b", title: "Track 10", albumTitle: "Alb", artistName: "Art",
                 trackNumber: 1, discNumber: 1, duration: 180, fileFormat: .flac,
                 filePath: "/Music/FolderA/Sub/d1t1b.flac", sourceID: "src-1"),
            Song(id: "s-d1-t1-a", title: "Track 2", albumTitle: "Alb", artistName: "Art",
                 trackNumber: 1, discNumber: 1, duration: 180, fileFormat: .flac,
                 filePath: "/Music/FolderA/Sub/d1t1a.flac", sourceID: "src-1"),
            Song(id: "s-other", title: "Outside", albumTitle: "Alb", artistName: "Art",
                 trackNumber: 1, discNumber: 1, duration: 180, fileFormat: .flac,
                 filePath: "/Music/FolderB/other.flac", sourceID: "src-1"),
        ]
        try catalog.apply(upserts: songs)
        let index = try LibraryFolderIndexBuilder.build(
            sources: [
                LibraryFolderSourceDescriptor(
                    sourceID: "src-1",
                    displayName: "NAS",
                    scanRoots: ["/Music"],
                    pathSemantics: .hierarchical
                )
            ],
            catalog: LibraryFolderCatalogInput(catalog: catalog, kinds: nil, ordersSpokenWordLikeShelf: false)
        )
        let folderANodeID = try #require(index.nodeID(containingSongID: "s-d1-t2"))
        let ordered = try catalog.visibleCarPlayFolderPlayOrder(
            in: folderANodeID, scope: .descendants, index: index
        )
        #expect(ordered.map { $0.id } == ["s-d1-t1-a", "s-d1-t1-b", "s-d1-t2", "s-d2-t1"])

        let directOnly = try catalog.visibleCarPlayFolderPlayOrder(
            in: folderANodeID, scope: .direct, index: index
        )
        #expect(directOnly.map { $0.id } == ["s-d1-t2", "s-d2-t1"])

        #expect(throws: CancellationError.self) {
            _ = try catalog.visibleCarPlayFolderPlayOrder(
                in: folderANodeID, scope: .descendants, index: index, isCancelled: { true }
            )
        }
    }

    @Test("TV-29: boundedQueueWindowAround caps queue size and centers or leads selected track")
    func boundedQueueWindowAround() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        let total = 1_500
        let songs = (0..<total).map { idx in
            Song(id: String(format: "q-%04d", idx), title: "Song \(idx)", albumTitle: "Album",
                 artistName: "Artist", trackNumber: idx + 1, duration: 180, fileFormat: .mp3,
                 filePath: "/Music/\(idx).mp3", sourceID: "src-q")
        }
        try catalog.apply(upserts: songs)

        let seqWindow = try #require(
            try catalog.boundedQueueWindowAround(songID: "q-0750", shuffled: false, limit: 200)
        )
        #expect(seqWindow.songIDs.count == 200)
        #expect(seqWindow.songIDs[seqWindow.selectedIndex] == "q-0750")

        let shufWindow = try #require(
            try catalog.boundedQueueWindowAround(songID: "q-0750", shuffled: true, limit: 200)
        )
        #expect(shufWindow.songIDs.count == 200)
        #expect(shufWindow.selectedIndex == 0)
        #expect(shufWindow.songIDs.first == "q-0750")
        #expect(Set(shufWindow.songIDs).count == 200)

        let missing = try catalog.boundedQueueWindowAround(songID: "does-not-exist", shuffled: false, limit: 200)
        #expect(missing == nil)
    }

    @Test("TV-36: forEachFolderMarkRow streams past 5,000 rows without truncation")
    func folderMarkRowsUntruncated() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        let count = LibraryScale.maxMaterializedRows + 120
        let songs = (0..<count).map { idx -> Song in
            let albumIdx = idx / 10
            var song = Song(
                id: "fm-\(idx)", title: "Track \(idx)", albumTitle: "Album \(albumIdx)",
                artistName: "Artist", trackNumber: idx % 10 + 1, duration: 120,
                fileFormat: .flac, filePath: "/Albums/Album-\(albumIdx)/\(idx).flac", sourceID: "src-fm"
            )
            song.albumID = "album-\(albumIdx)"
            return song
        }
        try catalog.apply(upserts: songs)
        var seenCount = 0
        var seenAlbums = Set<String>()
        try catalog.forEachFolderMarkRow(sourceID: "src-fm") { row in
            seenCount += 1
            if let albumID = row.albumID { seenAlbums.insert(albumID) }
            return true
        }
        #expect(seenCount == count)
        #expect(seenAlbums.contains("album-\((count - 1) / 10)"))
    }

    @Test("TV-30: scan lookup helpers resolve batches, CUE tracks, system folders, and delta rows")
    func scanLookupHelpers() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        var cue = Song(
            id: "cue-1", title: "Cue Track", albumTitle: "Cue Album", artistName: "Artist",
            trackNumber: 1, duration: 200, fileFormat: .flac, filePath: "/Music/Disc.flac",
            sourceID: "src-scan", revision: "rev-cue"
        )
        cue.cueSheetPath = "/Music/Disc.cue"
        cue.cueStartTime = 0
        let normal = Song(
            id: "norm-1", title: "Normal", albumTitle: "Album A", artistName: "Artist",
            duration: 180, fileFormat: .mp3, filePath: "/Music/A/track.mp3",
            sourceID: "src-scan", revision: "rev-norm"
        )
        let sys = Song(
            id: "sys-1", title: "Thumb", albumTitle: "Album A", artistName: "Artist",
            duration: 180, fileFormat: .mp3, filePath: "/Music/@eaDir/thumb.mp3",
            sourceID: "src-scan", revision: "rev-sys"
        )
        try catalog.apply(upserts: [cue, normal, sys])

        let batch = try catalog.existingScanSongs(
            sourceID: "src-scan", ids: ["norm-1"], filePaths: ["/Music/Disc.flac"]
        )
        #expect(Set(batch.map(\.id)) == ["norm-1", "cue-1"])

        let cues = try catalog.scanCueSongs(sourceID: "src-scan", filePaths: ["/Music/Disc.flac"])
        #expect(cues["/Music/Disc.flac"]?.map(\.id) == ["cue-1"])

        let sysIDs = try catalog.scanSystemFolderSongIDs(sourceID: "src-scan", folderPath: "/Music/@eaDir")
        #expect(sysIDs == ["sys-1"])

        var revRows: [LibraryCatalogScanIdentityRevision] = []
        try catalog.forEachScanIdentityRevision(sourceID: "src-scan") { row in
            revRows.append(row)
            return true
        }
        #expect(revRows.count == 3)

        let deltaRows = try catalog.scanAudiobookshelfDeltaRows(sourceID: "src-scan")
        #expect(deltaRows.first(where: { $0.id == "norm-1" })?.albumTitle == "Album A")
    }

    @Test("TV-34: retainedAssetMatches and retainedLocalCoverNames protect only surviving references")
    func retainedAssetMatches() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        var surviving = Song(
            id: "keep-1", title: "Keep", albumTitle: "Alb", artistName: "Art",
            duration: 180, fileFormat: .mp3, filePath: "/keep.mp3", sourceID: "src-a"
        )
        surviving.coverArtFileName = "shared-cover.jpg"
        surviving.lyricsFileName = "shared-lyrics.json"
        try catalog.apply(upserts: [surviving])

        let matches = try catalog.retainedAssetMatches(
            checkingSongIDs: ["keep-1", "gone-1"],
            coverNames: ["shared-cover.jpg", "orphan-cover.jpg"],
            lyricsNames: ["shared-lyrics.json", "orphan-lyrics.json"]
        )
        #expect(matches.retainedSongIDs == ["keep-1"])
        #expect(matches.protectedCoverNames == ["shared-cover.jpg"])
        #expect(matches.protectedLyricsNames == ["shared-lyrics.json"])

        let retainedCovers = try catalog.retainedLocalCoverNames(
            among: ["shared-cover.jpg", "orphan-cover.jpg"]
        )
        #expect(retainedCovers == ["shared-cover.jpg"])
    }

    @Test("TV-39: musicVideoSongIDsByDateAdded orders MV tracks newest-first")
    func musicVideoSongIDsByDateAdded() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        var mvOld = Song(
            id: "mv-old", title: "Old MV", duration: 200, fileFormat: .mp4,
            filePath: "/MV/old.mp4", sourceID: "src-mv", dateAdded: Date(timeIntervalSince1970: 100)
        )
        mvOld.mvPath = "/MV/old.mp4"
        var mvNew = Song(
            id: "mv-new", title: "New MV", duration: 200, fileFormat: .mp4,
            filePath: "/MV/new.mp4", sourceID: "src-mv", dateAdded: Date(timeIntervalSince1970: 500)
        )
        mvNew.mvPath = "/MV/new.mp4"
        let audio = Song(
            id: "audio-only", title: "Audio", duration: 200, fileFormat: .flac,
            filePath: "/Music/a.flac", sourceID: "src-mv", dateAdded: Date(timeIntervalSince1970: 900)
        )
        try catalog.apply(upserts: [mvOld, audio, mvNew])

        let ordered = try catalog.musicVideoSongIDsByDateAdded()
        #expect(ordered == ["mv-new", "mv-old"])
    }

    @Test("SR-04: forEachVisibleAlbum and albumRepresentativeCovers populate representative cover refs")
    func spotlightAlbumRepresentativeCovers() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        var track1 = Song(
            id: "alb-t1", title: "Opening", albumTitle: "Midnight", artistName: "Band",
            trackNumber: 1, duration: 200, fileFormat: .flac, filePath: "/Midnight/01.flac", sourceID: "src-s"
        )
        track1.albumID = "album-midnight"
        track1.coverArtFileName = "midnight-cover.jpg"
        var track2 = Song(
            id: "alb-t2", title: "Closing", albumTitle: "Midnight", artistName: "Band",
            trackNumber: 2, duration: 200, fileFormat: .flac, filePath: "/Midnight/02.flac", sourceID: "src-s"
        )
        track2.albumID = "album-midnight"
        try catalog.apply(upserts: [track1, track2])

        var seen: [LibraryCatalogSearchAlbum] = []
        _ = try catalog.readingOneVersion { read in
            try read.forEachVisibleAlbum { item in
                seen.append(item)
            }
        }
        let item = try #require(seen.first { $0.title == "Midnight" })
        #expect(item.representativeSongID == "alb-t1")
        #expect(item.representativeCoverRef == "midnight-cover.jpg")

        let repMap = try catalog.albumRepresentativeCovers(albumIDs: [item.id])
        #expect(repMap[item.id]?.songID == "alb-t1")
        #expect(repMap[item.id]?.coverRef == "midnight-cover.jpg")
    }
}
