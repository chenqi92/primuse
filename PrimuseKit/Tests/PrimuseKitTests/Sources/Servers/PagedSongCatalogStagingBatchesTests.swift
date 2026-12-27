import Foundation
import Testing
@testable import PrimuseKit

/// 分页收尾提交按游标一批一批读有变化的行:拼起来与一次读完的 `delta` 相同,每批不超过上限,
/// 补全只出现在收尾那一遍时能被「补全前 / 补全后」的计数看出来。
@Suite("Paged catalog staging batches")
struct PagedSongCatalogStagingBatchesTests {
    private static func temporaryStore() throws -> (store: PagedSongCatalogStagingStore, cleanup: () -> Void) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("staging-batches-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = try PagedSongCatalogStagingStore(path: directory.appendingPathComponent("staging.sqlite").path)
        return (store, { try? FileManager.default.removeItem(at: directory) })
    }

    private static func song(_ index: Int, title: String? = nil) -> Song {
        Song(
            id: "song-\(index)", title: title ?? "Song \(index)", duration: 180, fileFormat: .mp3,
            filePath: "/Music/song-\(index).mp3", sourceID: "source", fileSize: 1_024,
            dateAdded: Date(timeIntervalSince1970: 1_700_000_000), revision: "r1"
        )
    }

    /// 暂存 `count` 首,一页 `pageSize` 首,偶数序号记为服务端检查过元数据。
    private static func stage(
        _ store: PagedSongCatalogStagingStore, count: Int, pageSize: Int, songs: [Song]? = nil
    ) throws {
        try store.reset(sourceID: "source", stageSessionID: "s", ownerGeneration: 1, replacingStageSessionID: nil,
                        scopeFingerprint: "account", catalogRevision: "r1")
        let all = songs ?? (0..<count).map { song($0) }
        var offset = 0
        while offset < all.count {
            let page = Array(all[offset..<min(all.count, offset + pageSize)])
            let next = offset + page.count < all.count ? offset + page.count : nil
            let inspected = Set(page.enumerated().filter { ($0.offset + offset) % 2 == 0 }.map(\.element.id))
            try store.stagePage(
                sourceID: "source", stageSessionID: "s", scopeFingerprint: "account", catalogRevision: "r1",
                offset: offset, nextOffset: next, itemIDs: page.map(\.id), songs: page,
                metadataInspectedSongIDs: inspected, hierarchyItems: [], addedSongCount: page.count
            )
            offset += page.count
        }
    }

    @Test("Concatenated batches equal the single delta and none exceeds the limit")
    func batchesEqualDelta() throws {
        let (store, cleanup) = try Self.temporaryStore()
        defer { cleanup() }
        try Self.stage(store, count: 1_000, pageSize: 100)
        // 一半的行库里已有且与暂存相同,另一半库里的歌名不同(合并后要改),其余库里没有。
        var existing: [String: Song] = [:]
        for index in 0..<600 { existing["song-\(index)"] = index % 2 == 0 ? Self.song(index) : Self.song(index, title: "Old \(index)") }
        let lookup: ([String]) throws -> [String: Song] = { ids in
            Dictionary(uniqueKeysWithValues: ids.compactMap { id in existing[id].map { (id, $0) } })
        }
        let expected = try store.delta(sourceID: "source", existingByID: existing, batchSize: 100).upserts

        var gathered: [Song] = []
        var cursor = -1
        var largest = 0
        var scanned = 0
        var batches = 0
        while true {
            let batch = try store.nextChangedBatch(
                sourceID: "source", afterOrderKey: cursor, limit: 64, readBatchSize: 50, existingSongsByID: lookup
            )
            largest = max(largest, batch.upserts.count)
            gathered += batch.upserts
            scanned += batch.scannedRowCount
            cursor = batch.lastOrderKey
            batches += 1
            if batch.reachedEnd { break }
            #expect(batches < 200, "the cursor must advance")
        }
        #expect(largest <= 64)
        #expect(gathered == expected)
        #expect(scanned == 1_000)
        #expect(batches > 1)
    }

    @Test("A batch stops exactly at the limit even in the middle of a read")
    func limitStopsInTheMiddleOfARead() throws {
        let (store, cleanup) = try Self.temporaryStore()
        defer { cleanup() }
        try Self.stage(store, count: 300, pageSize: 100)
        let first = try store.nextChangedBatch(
            sourceID: "source", afterOrderKey: -1, limit: 7, readBatchSize: 100, existingSongsByID: { _ in [:] }
        )
        #expect(first.upserts.count == 7)
        #expect(!first.reachedEnd)
        let second = try store.nextChangedBatch(
            sourceID: "source", afterOrderKey: first.lastOrderKey, limit: 7, readBatchSize: 100, existingSongsByID: { _ in [:] }
        )
        #expect(second.upserts.first?.id == "song-7")
    }

    @Test("An unchanged prefix yields a durable cursor without losing the first later change")
    func checkpointUnchangedRows() throws {
        let (store, cleanup) = try Self.temporaryStore()
        defer { cleanup() }
        try Self.stage(store, count: 11, pageSize: 5)
        let known = Dictionary(uniqueKeysWithValues: (0..<7).map { ("song-\($0)", Self.song($0)) })
        let first = try store.nextChangedBatch(
            sourceID: "source", afterOrderKey: -1, limit: 5, readBatchSize: 4, comparisonLimit: 7
        ) { _ in known }
        #expect(first.upserts.isEmpty && !first.reachedEnd)
        #expect(first.scannedRowCount == 7)
        var state = SubsonicCatalogResumeState(
            stageSessionID: "s", catalogRevision: nil, nextOffset: nil,
            completedPageCount: 3, stagedSongCount: 11, stagedItemCount: 11, firstPageItemIDs: ["song-0"]
        )
        let feed = LibraryCatalogChangeCursor(epoch: "test", seq: 9)
        state.commitProgress = PagedCatalogCommitProgress(
            comparedCount: first.lastOrderKey + 1, changedCount: 0, catalogCursor: feed, albumDigest: nil
        )
        let restored = try JSONDecoder().decode(SubsonicCatalogResumeState.self, from: JSONEncoder().encode(state))
        let cursor = try #require(restored.commitProgress)
        #expect(cursor.catalogCursor == feed)
        #expect(cursor.matches(stagedCount: 11, albumDigest: nil))
        #expect(!cursor.matches(stagedCount: 6, albumDigest: nil))
        #expect(try store.nextComparisonContainsAllChanges(
            sourceID: "source", startingAt: cursor.comparedCount, changedIDs: ["song-7", "song-10"]
        ))
        #expect(try !store.nextComparisonContainsAllChanges(
            sourceID: "source", startingAt: cursor.comparedCount, changedIDs: ["song-6", "song-7"]
        ))
        let rest = try store.nextChangedBatch(
            sourceID: "source", afterOrderKey: cursor.comparedCount - 1, limit: 5, readBatchSize: 4, comparisonLimit: 7
        ) { _ in known }
        #expect(rest.reachedEnd)
        #expect(rest.upserts.map(\.id) == ["song-7", "song-8", "song-9", "song-10"])
    }

    @Test("A different set of album details with the same size invalidates the compared prefix")
    func changedAlbumDetails() throws {
        let album = ServerCatalogAlbumMetadata(id: "a", artist: "North", created: nil, libraryID: nil)
        var enrichment = ServerCatalogEnrichment(albums: ["a": album])
        let initial = try PagedCatalogCommitProgress.digest(for: enrichment)
        let saved = PagedCatalogCommitProgress(
            comparedCount: 2, changedCount: 1, catalogCursor: .init(epoch: "test", seq: 1), albumDigest: initial
        )
        #expect(saved.matches(stagedCount: 10, albumDigest: initial))
        enrichment.albums["a"]?.artist = "South"
        let changed = try PagedCatalogCommitProgress.digest(for: enrichment)
        #expect(!saved.matches(stagedCount: 10, albumDigest: changed))
    }

    @Test("Inspected ids stream in chunks and equal the delta's set")
    func inspectedIDsStream() throws {
        let (store, cleanup) = try Self.temporaryStore()
        defer { cleanup() }
        try Self.stage(store, count: 250, pageSize: 100)
        let expected = try store.delta(sourceID: "source", existingByID: [:]).metadataInspectedSongIDs
        var gathered = Set<String>()
        var cursor = -1
        var chunks = 0
        while true {
            let chunk = try store.nextInspectedSongIDs(sourceID: "source", afterOrderKey: cursor, limit: 20)
            guard !chunk.ids.isEmpty else { break }
            #expect(chunk.ids.count <= 20)
            gathered.formUnion(chunk.ids)
            cursor = chunk.lastOrderKey
            chunks += 1
        }
        #expect(gathered == expected)
        #expect(chunks > 1)
    }

    @Test("Album enrichment applied only at the end shows up as the difference")
    func enrichmentIsTheDifference() throws {
        let (store, cleanup) = try Self.temporaryStore()
        defer { cleanup() }
        var staged: [Song] = []
        for index in 0..<40 {
            var song = Self.song(index)
            song.serverCatalogAlbum = ServerCatalogAlbumReference(id: "album-\(index % 4)", taggedArtist: nil)
            staged.append(song)
        }
        try Self.stage(store, count: staged.count, pageSize: 10, songs: staged)
        // 库里的行是分页入库时的样子:没有套过补全。
        var existing: [String: Song] = [:]
        for song in staged { existing[song.id] = song }
        let albums = Dictionary(uniqueKeysWithValues: (0..<4).map { index in
            ("album-\(index)", ServerCatalogAlbumMetadata(
                id: "album-\(index)", artist: "Artist", created: Date(timeIntervalSince1970: 1_600_000_000),
                libraryID: "2", releaseType: nil
            ))
        })
        let enrichment = ServerCatalogEnrichment(albums: albums)
        let lookup: ([String]) throws -> [String: Song] = { ids in
            Dictionary(uniqueKeysWithValues: ids.compactMap { id in existing[id].map { (id, $0) } })
        }
        let plain = try store.nextChangedBatch(
            sourceID: "source", afterOrderKey: -1, limit: 100, existingSongsByID: lookup
        )
        #expect(plain.upserts.isEmpty, "without enrichment the stored rows already match")
        let differences = PagedSongCatalogFieldDifferences()
        let enriched = try store.nextChangedBatch(
            sourceID: "source", afterOrderKey: -1, limit: 100, enrichment: enrichment,
            differences: differences, existingSongsByID: lookup
        )
        #expect(enriched.upserts.count == staged.count)
        #expect(differences.changedBeforeEnrichmentCount == 0)
        #expect(differences.changedAfterEnrichmentCount == staged.count)
        #expect(differences.summary().contains("serverAlbumDateAdded"))

        // 若预览阶段已直接写入补全后的歌曲，收尾比对不再产生重复重写。
        var alreadyEnriched: [String: Song] = [:]
        for song in staged { alreadyEnriched[song.id] = enrichment.applying(to: song) }
        let noRewrite = try store.nextChangedBatch(
            sourceID: "source", afterOrderKey: -1, limit: 100, enrichment: enrichment,
            existingSongsByID: { ids in
                Dictionary(uniqueKeysWithValues: ids.compactMap { id in alreadyEnriched[id].map { (id, $0) } })
            }
        )
        #expect(noRewrite.upserts.isEmpty)
        #expect(noRewrite.scannedRowCount == staged.count)
        #expect(noRewrite.reachedEnd)
    }

    @Test("A difference inside the content box names the field that differs")
    func contentMetadataDifferenceNamesTheInnerField() {
        let base = Song(id: "s", title: "Song", fileFormat: .flac, filePath: "/songs/s.flac", sourceID: "source")
        var credited = base
        credited.contentMetadata = SongContentMetadata(
            releaseType: "album", artistCredits: [TrackArtistCredit(name: "Guest", role: "Featuring")]
        )
        var serverOnly = base
        serverOnly.contentMetadata = SongContentMetadata(releaseType: "album")
        let fields = PagedSongCatalogFieldDifferences.differingFields(credited, serverOnly)
        #expect(fields.contains("contentMetadata"))
        #expect(fields.contains("contentMetadata.artistCredits"))
        #expect(!fields.contains("contentMetadata.releaseType"))
        // 一边根本没有内容信息:那一边有的子字段都算不同。
        let none = PagedSongCatalogFieldDifferences.differingFields(credited, base)
        #expect(none.contains("contentMetadata.releaseType"))
        #expect(PagedSongCatalogFieldDifferences.differingFields(base, base).isEmpty)
    }

    @Test("The deletion plan over a missing set equals the plan over two whole sets")
    func planOverMissingEqualsPlanOverSets() {
        let existing = Set((0..<200).map { "song-\($0)" })
        let authoritative = Set((0..<150).map { "song-\($0)" })
        let missing = existing.subtracting(authoritative)
        for mode in [ServerCatalogRemovalMode.confirmFirst, .immediate] {
            let whole = ServerCatalogDeletionConfirmationPolicy.plan(
                existingSongIDs: existing, authoritativeSongIDs: authoritative, previousMissingCounts: [:],
                previousEvidenceRevision: nil, currentRevision: "r@s", removalMode: mode
            )
            let streamed = ServerCatalogDeletionConfirmationPolicy.plan(
                missing: missing, existingCount: existing.count, listedNothing: false, previousMissingCounts: [:],
                previousEvidenceRevision: nil, currentRevision: "r@s", removalMode: mode
            )
            #expect(whole == streamed)
        }
        // 缺的比例够大时仍按「大批消失」算(与整集合版同一个门槛)。
        let mass = ServerCatalogDeletionConfirmationPolicy.plan(
            missing: missing, existingCount: existing.count, listedNothing: false, previousMissingCounts: [:],
            previousEvidenceRevision: nil, currentRevision: "r@s"
        )
        #expect(mass.isMassDisappearance)
        #expect(mass.confirmedDeletionSongIDs.isEmpty)
    }
}
