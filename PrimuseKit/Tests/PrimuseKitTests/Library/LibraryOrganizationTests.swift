import Foundation
import Testing
@testable import PrimuseKit

@Suite("Release categories and artist merging")
struct LibraryOrganizationTests {
    private func song(artist: String? = "English B", albumArtist: String? = "English B", native: [String]? = nil) -> Song {
        Song(id: "track", title: "Track", artistName: artist, sourceArtistNames: native, albumArtistName: albumArtist, fileFormat: .flac, filePath: "album/track.flac", sourceID: "source")
    }

    @Test func explicitTypesTakePriorityAndOverlap() {
        #expect(AlbumReleaseClassification.categories(title: "Show", releaseTypes: ["ep; live"]) == [.singleEP, .live])
        #expect(AlbumReleaseClassification.categories(title: "Show", releaseTypes: ["album", "live"]) == [.album, .live])
        #expect(AlbumReleaseClassification.categories(title: "Song - Single", releaseTypes: ["album"]) == [.album])
    }

    @Test func missingTypesUseReleaseTitleWithoutSubstringGuesses() {
        #expect(AlbumReleaseClassification.categories(title: "Show (Live) - EP", releaseTypes: []) == [.singleEP, .live])
        #expect(AlbumReleaseClassification.categories(title: "Live at Wembley", releaseTypes: []) == [.live])
        #expect(AlbumReleaseClassification.categories(title: "Olive", releaseTypes: []) == [.album])
        #expect(AlbumReleaseClassification.categories(title: "Live Forever", releaseTypes: []) == [.album])
        #expect(AlbumReleaseClassification.categories(title: "One Track From an Album", releaseTypes: []) == [.album])
    }

    @Test @MainActor func manualChoiceSurvivesRestartAndArtistRename() throws {
        let suite = "ReleaseCategoriesTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AlbumReleaseCategoryStore(defaults: defaults)
        store.set([.singleEP, .live], albumID: "old", songIDs: ["track"])
        let restored = AlbumReleaseCategoryStore(defaults: defaults)
        #expect(restored.categories(album: Album(id: "renamed", title: "Album"), songs: [song()]) == [.singleEP, .live])
        restored.set(nil, albumID: "renamed", songIDs: ["track"])
        #expect(restored.override(albumID: "old", songIDs: ["track"]) == nil)
        #expect(restored.categories(album: Album(id: "renamed", title: "Album"), songs: [song()]) == [.album])
    }

    /// 手动改分类的起点(`categories(album:songs:)`)与列表、详情页显示的(`AlbumReleaseMetadataIndex`,经
    /// `AlbumReleaseCategoryRule`)同一个口径:去掉首尾空白的标题与以前逐字相同,带首尾空白的标题现在也按去掉之后的算;
    /// 手动选过的照旧优先,存着的选择一个字节都不变。
    @Test @MainActor func manualChangeStartsFromTheRuleTheShelvesUse() throws {
        let suite = "ReleaseCategoryRuleTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AlbumReleaseCategoryStore(defaults: defaults)
        let titles = ["Show", "Blue - Single", "Live at Wembley", "Show (Live) - EP", "Olive", "Live Forever",
                      "Night Live", "演唱会", "晚风 单曲", "Tour (Live)"]
        let typeSets: [[String?]] = [[], [nil], [""], ["album"], ["ep", nil], ["live", "album"], ["ep; live"], ["mixtape"]]
        var changedByPadding = 0
        for title in titles {
            for padded in [title, " \(title)", "\(title) ", "\n\(title)\t "] {
                for types in typeSets {
                    let songs = types.enumerated().map { index, type -> Song in
                        var song = Song(id: "s\(index)", title: "T\(index)", albumTitle: padded, fileFormat: .flac,
                                        filePath: "/a/\(index).flac", sourceID: "source")
                        song.albumID = "album"
                        if let type { song.contentMetadata = SongContentMetadata(releaseType: type) }
                        return song
                    }
                    let album = Album(id: "album", title: padded)
                    var shelves = AlbumReleaseMetadataIndex()
                    songs.forEach { shelves.include($0) }
                    shelves.prepare(albums: [album])
                    let start = store.categories(album: album, songs: songs)
                    #expect(start == shelves.categories(albumID: album.id), "\(padded.debugDescription) \(types)")
                    let before = AlbumReleaseClassification.categories(title: padded, releaseTypes: types.compactMap { $0 })
                    #expect(start == AlbumReleaseClassification.categories(title: title, releaseTypes: types.compactMap { $0 }))
                    if padded == title { #expect(start == before, "a trimmed title answers as before") }
                    if start != before { changedByPadding += 1 }
                }
            }
        }
        #expect(changedByPadding > 0, "the old copy got some padded titles wrong")

        let song = Song(id: "s0", title: "T", albumTitle: " Live at Wembley ", fileFormat: .flac, filePath: "/a.flac", sourceID: "source")
        store.set([.singleEP], albumID: "album", songIDs: [song.id])
        let stored = defaults.data(forKey: "library.releaseCategories.v1")
        #expect(store.categories(album: Album(id: "album", title: " Live at Wembley "), songs: [song]) == [.singleEP])
        #expect(defaults.data(forKey: "library.releaseCategories.v1") == stored, "reading never rewrites a stored choice")
        #expect(store.classifications(albums: [Album(id: "other", title: " Live at Wembley ")], songs: []) == ["other": [.live]])
    }

    @Test func releaseTagsPersistAndFillMissingContent() throws {
        var original = song()
        original.contentMetadata = SongContentMetadata(releaseType: "ep;live")
        let decoded = try JSONDecoder().decode(Song.self, from: JSONEncoder().encode(original))
        #expect(decoded.contentMetadata?.releaseType == "ep;live")
        #expect(SongContentMetadata(copyright: "Label").fillingMissing(from: original.contentMetadata).releaseType == "ep;live")
        let parsed = EmbeddedTagMetadataParser.metadata(fromTagValues: ["MusicBrainz Album Type": ["ep", "live"]])
        #expect(parsed.releaseType == "ep; live")
        #expect(!parsed.isEmpty)
    }

    @Test func id3AndMP4ReadReleaseTypesWithoutOtherTags() throws {
        func atom(_ name: String, _ payload: Data) -> Data {
            var length = UInt32(payload.count + 8).bigEndian
            return withUnsafeBytes(of: &length) { Data($0) } + Data(name.utf8) + payload
        }
        let userText = Data([3]) + Data("MusicBrainz Album Type".utf8) + Data([0]) + Data("ep;live".utf8)
        var frameSize = UInt32(userText.count).bigEndian
        let frame = Data("TXXX".utf8) + withUnsafeBytes(of: &frameSize) { Data($0) } + Data([0, 0]) + userText
        let tagSize = Data([21, 14, 7, 0].map { UInt8((frame.count >> $0) & 0x7F) })
        let tag = Data([0x49, 0x44, 0x33, 3, 0, 0]) + tagSize + frame
        #expect(ID3TextMetadataParser.parse(head: tag, tail: nil)?.releaseType == "ep;live")
        let freeform = atom("----", atom("mean", Data(repeating: 0, count: 4) + Data("com.apple.iTunes".utf8))
            + atom("name", Data(repeating: 0, count: 4) + Data("MusicBrainz Album Type".utf8))
            + atom("data", Data([0, 0, 0, 1, 0, 0, 0, 0]) + Data("single;live".utf8)))
        let mp4 = atom("moov", atom("udta", atom("meta", Data(repeating: 0, count: 4) + atom("ilst", freeform))))
        #expect(ISOBaseMediaLyricsParser.contentMetadata(in: mp4)?.releaseType == "single;live")
    }

    @Test func cooperativeTrackKeepsOtherContributors() {
        let original = song(artist: "English B; Guest", albumArtist: "English B; Producer")
        let merged = ArtistMergePolicy.applying(to: original, names: ["English B", "中文A（English B）"], canonicalName: "中文A")
        #expect(merged.artistName == "中文A; Guest")
        #expect(merged.sourceArtistNames == ["中文A", "Guest"])
        #expect(ArtistNameParser.names(rawName: merged.albumArtistName) == ["中文A", "Producer"])
        #expect(merged.title == original.title)
    }

    @Test func nativeNamesAndProtectedBandRemainWhole() {
        let original = song(artist: "English B; AC/DC; Salt, Paper & Lantern", native: ["English B", "AC/DC", "Salt, Paper & Lantern"])
        let merged = ArtistMergePolicy.applying(to: original, names: ["English B"], canonicalName: "中文A")
        #expect(merged.sourceArtistNames == ["中文A", "AC/DC", "Salt, Paper & Lantern"])
        #expect(ArtistMergePolicy.applying(to: song(artist: "AC/DC"), names: ["AC"], canonicalName: "Other").artistName == "AC/DC")
    }

    @Test func albumArtistOnlyDoesNotReplaceTrackPerformers() {
        let merged = ArtistMergePolicy.applying(to: song(artist: "Guest", albumArtist: "English B"), names: ["English B"], canonicalName: "中文A")
        #expect(merged.artistName == "Guest")
        #expect(merged.albumArtistName == "中文A")
        #expect(SongUserMetadataPolicy.editableFieldsChanged(from: song(artist: "Guest", albumArtist: "English B"), to: merged))
    }

    @Test func duplicateAliasesCollapseWithoutDroppingGuest() {
        let merged = ArtistMergePolicy.applying(to: song(artist: "English B; 中文A; Guest"), names: ["English B", "中文A"], canonicalName: "中文A")
        #expect(merged.sourceArtistNames == ["中文A", "Guest"])
    }

    @Test func localMergeRemainsAuthoritativeAfterRescan() {
        let original = song()
        var merged = ArtistMergePolicy.applying(to: original, names: ["English B"], canonicalName: "中文A")
        merged.userMetadataEditedAt = Date()
        let rescanned = SongUserMetadataPolicy.preservingUserEdits(from: merged, in: original)
        #expect(rescanned.artistName == "中文A")
        #expect(rescanned.albumArtistName == "中文A")
    }

    @Test func suggestionsRequireAnExactAliasAndRespectDismissals() {
        let suggestions = ArtistMergePolicy.suggestions(names: ["中文A（English B）", "English B", "English", "Other English B", "Unknown Artist"])
        #expect(suggestions.count == 1)
        #expect(Set(suggestions.first?.names ?? []) == ["中文A（English B）", "English B"])
        #expect(ArtistMergePolicy.suggestions(names: ["中文A（English B）", "English B"], dismissed: Set(suggestions.map(\.id))).isEmpty)
    }
}

@Suite("Incremental release classification")
struct AlbumReleaseMetadataIndexTests {
    private func track(_ id: String, album: String = "a", title: String = "Show - EP", type: String? = nil) -> Song {
        var song = Song(id: id, title: id, albumTitle: title, fileFormat: .flac, filePath: id, sourceID: "s")
        song.albumID = album
        song.contentMetadata = type.map { SongContentMetadata(releaseType: $0) }
        return song
    }

    @Test func patchesAndRemovalsPreserveOtherTracksAndTitleFallback() {
        var index = AlbumReleaseMetadataIndex()
        let first = track("1", type: "album; live")
        let second = track("2", type: "LIVE")
        index.include(first)
        index.include(second)
        index.prepare(albums: [Album(id: "a", title: "Show - EP")])
        #expect(index.categories(albumID: "a") == [.album, .live])
        let untagged = track("1")
        let changed = index.replace(first, with: untagged)
        #expect(changed)
        #expect(index.categories(albumID: "a") == [.live])
        index.remove(second)
        #expect(index.categories(albumID: "a") == [.singleEP])
        var lyricEdit = untagged
        lyricEdit.lyricsText = "new lyrics"
        lyricEdit.coverArtFileName = "new.jpg"
        let unrelatedChanged = index.replace(untagged, with: lyricEdit)
        #expect(!unrelatedChanged)
    }

    @Test func removingExplicitTypeKeepsTheNormalizedAlbumTitle() {
        var index = AlbumReleaseMetadataIndex()
        let tagged = track("1", title: "单曲  ", type: "album")
        index.include(tagged)
        index.prepare(albums: [Album(id: "a", title: "单曲")])
        index.replace(tagged, with: track("1", title: "单曲  "))
        #expect(index.categories(albumID: "a") == [.singleEP])
    }

    @Test func albumMoveUpdatesOnlyItsTwoAggregates() {
        var index = AlbumReleaseMetadataIndex()
        let original = track("1", type: "live")
        let sibling = track("2", type: "album")
        index.include(original)
        index.include(sibling)
        index.prepare(albums: [Album(id: "a", title: "Show - EP"), Album(id: "b", title: "Other")])
        let moved = track("1", album: "b", title: "Other", type: "live")
        index.replace(original, with: moved)
        #expect(index.categories(albumID: "a") == [.album])
        #expect(index.categories(albumID: "b") == [.live])
    }

    @Test func millionTracksUseAlbumAggregatesAndAllowSingleTrackUpdates() {
        let clock = ContinuousClock()
        let start = clock.now
        let albumCount = 100_000
        var index = AlbumReleaseMetadataIndex()
        for album in 0..<albumCount {
            let albumID = "a\(album)"
            for number in 0..<10 {
                index.include(track("\(album)-\(number)", album: albumID, title: "Release", type: number == 0 ? "ep" : nil))
            }
        }
        index.prepare(albums: (0..<albumCount).map { Album(id: "a\($0)", title: "Release") })
        let buildTime = start.duration(to: clock.now)
        #expect(index.albumCount == albumCount)
        let updateStart = clock.now
        let previous = track("99999-0", album: "a99999", title: "Release", type: "ep")
        let updated = track("99999-0", album: "a99999", title: "Release", type: "album; live")
        index.replace(previous, with: updated)
        #expect(index.categories(albumID: "a99999") == [.album, .live])
        #expect(index.categories(albumID: "a0") == [.singleEP])
        #expect(index.categories(albumID: "a50000") == [.singleEP])
        print("Release index: 1,000,000 tracks / 100,000 albums build=\(buildTime), single update=\(updateStart.duration(to: clock.now))")
    }

    @Test @MainActor func manualChoicesTravelBetweenDevicesAndClearingSticks() throws {
        let suites = ["ReleaseSyncA-\(UUID().uuidString)", "ReleaseSyncB-\(UUID().uuidString)"]
        let defaultsA = try #require(UserDefaults(suiteName: suites[0]))
        let defaultsB = try #require(UserDefaults(suiteName: suites[1]))
        defer { suites.forEach { UserDefaults().removePersistentDomain(forName: $0) } }
        let a = AlbumReleaseCategoryStore(defaults: defaultsA)
        let b = AlbumReleaseCategoryStore(defaults: defaultsB)
        func at(_ seconds: Double) -> Date { Date(timeIntervalSince1970: seconds) }

        a.set([.singleEP], albumID: "x", songIDs: ["1"], at: at(100))
        var result = b.merge(a.syncDocument, now: at(200))
        #expect(result == .init(changed: true, needsPush: false))
        #expect(b.override(albumID: "x") == [.singleEP])
        #expect(b.override(albumID: "renamed", songIDs: ["1"]) == [.singleEP])

        // Cleared on the other device later: the clearing wins here too.
        b.set(nil, albumID: "x", songIDs: ["1"], at: at(300))
        result = a.merge(b.syncDocument, now: at(400))
        #expect(result.changed)
        #expect(a.override(albumID: "x", songIDs: ["1"]) == nil)

        // An older choice from a device that missed the clearing does not bring it back,
        // and this device's newer state should go up.
        let stale = AlbumReleaseCategoryStore.SyncDocument(items: ["album:x": .init(categories: [.live], updatedAt: 150)])
        result = a.merge(stale, now: at(500))
        #expect(result == .init(changed: false, needsPush: true))
        #expect(a.override(albumID: "x") == nil)

        // Choices made on both devices for different albums both survive.
        a.set([.live], albumID: "y", songIDs: [], at: at(600))
        b.set([.album], albumID: "z", songIDs: [], at: at(610))
        #expect(a.merge(b.syncDocument, now: at(700)).needsPush)
        b.merge(a.syncDocument, now: at(700))
        #expect(a.override(albumID: "z") == [.album])
        #expect(b.override(albumID: "y") == [.live])
        #expect(a.syncDocument == b.syncDocument)

        // Kept across launches, and the cloud copy round-trips.
        #expect(AlbumReleaseCategoryStore(defaults: defaultsA).syncDocument == a.syncDocument)
        let data = try #require(a.syncDocument.encoded())
        #expect(AlbumReleaseCategoryStore.SyncDocument.decode(data) == a.syncDocument)
        // Over the budget, song keys are left out first.
        let trimmed = try #require(a.syncDocument.encoded(byteBudget: data.count - 1))
        let decoded = try #require(AlbumReleaseCategoryStore.SyncDocument.decode(trimmed))
        #expect(!decoded.items.isEmpty)
        #expect(decoded.items.keys.allSatisfy { $0.hasPrefix("album:") })
    }

    @Test @MainActor func manualSnapshotResolvesOnlyOverridesAndKeepsLatestChoiceAfterMerge() throws {
        let suite = "ReleaseOverrideIndex-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AlbumReleaseCategoryStore(defaults: defaults)
        var lookups = 0
        #expect(store.snapshot.resolved(albumIDForSong: { _ in lookups += 1; return nil }) == [:])
        #expect(lookups == 0)
        store.set([.live], albumID: "old", songIDs: ["1"])
        store.set([.singleEP], albumID: "new", songIDs: ["2"])
        let result = store.snapshot.resolved(albumIDForSong: { _ in lookups += 1; return "merged" })
        #expect(lookups == 2)
        #expect(result?["merged"] == [.singleEP])
        #expect(store.snapshot.resolved(albumIDForSong: { _ in "merged" }, isCancelled: { true }) == nil)
        store.set(nil, albumID: "merged", songIDs: ["1", "2"])
        #expect(store.snapshot.isEmpty)
    }
}
