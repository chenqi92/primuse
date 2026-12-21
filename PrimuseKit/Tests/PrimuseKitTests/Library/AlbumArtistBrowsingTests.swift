import Foundation
import Testing
@testable import PrimuseKit

@Suite("Album artist browsing")
struct AlbumArtistBrowsingTests {
    @Test("Singles, EPs and untagged one-song albums do not make an album artist")
    func singleOnlyAlbumArtistsDropOut() {
        let full = AlbumArtistReleaseFilter.countsAsFullRelease
        #expect(full([.album], false, 10))
        #expect(!full([.singleEP], false, 4))
        // Nothing in the tags or title said what it is, and it holds one song.
        #expect(!full([.album], false, 1))
        #expect(full([.live], false, 1))
        #expect(full([.singleEP, .live], false, 2))
        // A manual choice wins in both directions.
        #expect(full([.album], true, 1))
        #expect(!full([.singleEP], true, 12))

        let artists = [
            artist("a", "Full", albums: 2, songs: 12),
            artist("b", "Guest", albums: 1, songs: 1),
            artist("c", "None", albums: 0, songs: 0),
        ]
        let kept = AlbumArtistReleaseFilter.artists(
            artists,
            albumIDsByArtistID: ["a": ["lp", "duet"], "b": ["duet"]],
            isFullRelease: { $0 == "lp" }
        )
        #expect(kept.map(\.id) == ["a"])
    }

    @Test("Unknown or missing preference falls back to all artists")
    func modeResolution() {
        #expect(ArtistBrowseMode.resolved(nil) == .allArtists)
        #expect(ArtistBrowseMode.resolved("bogus") == .allArtists)
        #expect(ArtistBrowseMode.resolved("albumArtists") == .albumArtists)
    }

    @Test("Each album counts once under its album artist; guests on a compilation drop out")
    func compilationGuestsDropOut() {
        let trackArtists = [
            artist("a-testora", "Testora", albums: 0, songs: 9, thumbnail: "testora.jpg"),
            artist("b-guest", "Guest", albums: 0, songs: 1),
            artist("c-chen", "陈试声", albums: 2, songs: 21),
        ]
        let albums = [
            album("hits", title: "Hits", artistID: "v-various", artistName: "Various Artists", songs: 15),
            album("some", title: "某张专辑", artistID: "c-chen", artistName: "陈试声", songs: 10),
            album("days", title: "Sample Days", artistID: "a-testora", artistName: "Testora", songs: 11),
            album("boats", title: "纸船集", artistID: "c-chen", artistName: "陈试声", songs: 11),
        ]

        let index = AlbumArtistIndexBuilder.build(
            albums: albums,
            trackArtists: trackArtists,
            trackArtistsByID: Dictionary(uniqueKeysWithValues: trackArtists.map { ($0.id, $0) }),
            configuration: .defaultValue,
            artistID: ArtistIdentityPolicy.groupingKey
        )

        #expect(index.artists.count == 3)
        #expect(Set(index.artists.map(\.name)) == Set(["Testora", "Various Artists", "陈试声"]))
        let chen = index.artists.first { $0.id == "c-chen" }
        #expect(chen?.albumCount == 2)
        #expect(chen?.songCount == 21)
        #expect(index.artists.first { $0.id == "a-testora" }?.thumbnailPath == "testora.jpg")
        #expect(index.artists.first { $0.id == "v-various" }?.songCount == 15)
        #expect(index.albumIDsByAlbumOnlyArtistID == ["v-various": ["hits"]])
    }

    @Test("A shared artist keeps the track artist's spelling so the list matches the artist page")
    func sharedArtistKeepsTrackSpelling() {
        let trackArtists = [artist("x", "The Mock Quartet", albums: 1, songs: 12)]
        let albums = [album("road", title: "Sample Road", artistID: "x", artistName: "the mock quartet", songs: 17)]

        let index = AlbumArtistIndexBuilder.build(
            albums: albums,
            trackArtists: trackArtists,
            trackArtistsByID: ["x": trackArtists[0]],
            configuration: .defaultValue,
            artistID: ArtistIdentityPolicy.groupingKey
        )

        #expect(index.artists.map(\.name) == ["The Mock Quartet"])
        // The artist page lists the 12 songs they perform, not the album's 17.
        #expect(index.artists.first?.songCount == 12)
        #expect(index.albumIDsByAlbumOnlyArtistID.isEmpty)
    }

    @Test("Album-only artists are merged into the existing order without disturbing it")
    func albumOnlyArtistsMergeIntoOrder() {
        let trackArtists = [
            artist("1", "Alto Sample", albums: 1, songs: 1),
            artist("2", "Cobalt Lanterns", albums: 1, songs: 1),
            artist("3", "Mira Sol", albums: 1, songs: 1),
        ]
        let albums = [
            album("m", title: "M", artistID: "3", artistName: "Mira Sol", songs: 1),
            album("z", title: "Z", artistID: "9", artistName: "Zed & Friends", songs: 2),
            album("a", title: "A", artistID: "1", artistName: "Alto Sample", songs: 1),
            album("b", title: "B", artistID: "8", artistName: "Birch & Glass", songs: 3),
            album("b2", title: "B2", artistID: "8", artistName: "Birch & Glass", songs: 4),
            album("c", title: "C", artistID: "2", artistName: "Cobalt Lanterns", songs: 1),
        ]

        let index = AlbumArtistIndexBuilder.build(
            albums: albums,
            trackArtists: trackArtists,
            trackArtistsByID: Dictionary(uniqueKeysWithValues: trackArtists.map { ($0.id, $0) }),
            configuration: .defaultValue,
            artistID: ArtistIdentityPolicy.groupingKey
        )

        #expect(index.artists.map(\.name) == ["Alto Sample", "Birch & Glass", "Cobalt Lanterns", "Mira Sol", "Zed & Friends"])
        #expect(index.artists.first { $0.id == "8" }?.albumCount == 2)
        #expect(index.artists.first { $0.id == "8" }?.songCount == 7)
        #expect(index.albumIDsByAlbumOnlyArtistID["8"] == ["b", "b2"])
    }

    @Test("Track artists without an album of their own are left out")
    func trackArtistsWithoutAlbumsAreLeftOut() {
        let trackArtists = [artist("1", "Solo", albums: 0, songs: 3)]
        let index = AlbumArtistIndexBuilder.build(
            albums: [album("x", title: "X", artistID: nil, artistName: nil, songs: 3)],
            trackArtists: trackArtists,
            trackArtistsByID: ["1": trackArtists[0]],
            configuration: .defaultValue,
            artistID: ArtistIdentityPolicy.groupingKey
        )
        #expect(index.artists.isEmpty)
        #expect(index.albumIDsByAlbumOnlyArtistID.isEmpty)
    }

    private func artist(_ id: String, _ name: String, albums: Int, songs: Int, thumbnail: String? = nil) -> Artist {
        Artist(id: id, name: name, albumCount: albums, songCount: songs, thumbnailPath: thumbnail)
    }

    @Test("Collaborations share albums between credited artists without a synthetic group")
    func collaborationsUseIndividualCredits() throws {
        let artists = [
            artist("a", "A", albums: 1, songs: 5, thumbnail: "a.jpg"),
            artist("b", "B", albums: 0, songs: 3)
        ]
        let collaboration = album("duet", title: "Duet", artistID: "a-and-b", artistName: "A & B", songs: 1)
        let albums = [
            album("solo", title: "Solo", artistID: "a", artistName: "A", songs: 2),
            collaboration,
            collaboration,
            album("second", title: "Second", artistID: "repeated", artistName: "A / a & B", songs: 2)
        ]
        let index = AlbumArtistIndexBuilder.build(
            albums: albums, trackArtists: artists,
            trackArtistsByID: Dictionary(uniqueKeysWithValues: artists.map { ($0.id, $0) }),
            configuration: .init(separators: ["&", "/"], protectedNames: [], displaySeparator: " / "),
            artistID: ArtistIdentityPolicy.groupingKey
        )
        #expect(index.artists.map(\.name) == ["A", "B"])
        let a = try #require(index.artists.first { $0.id == "a" })
        let b = try #require(index.artists.first { $0.id == "b" })
        #expect(a.albumCount == 3 && a.songCount == 5 && a.thumbnailPath == "a.jpg")
        #expect(b.albumCount == 2 && b.songCount == 3)
        #expect(index.albumIDsByArtistID["a"] == ["solo", "duet", "second"])
        #expect(index.albumIDsByArtistID["b"] == ["duet", "second"])
        #expect(index.albumIDsByAlbumOnlyArtistID.isEmpty)
    }

    @Test("Album-only collaborators retain album lookup and full-width matching")
    func albumOnlyCollaboratorsKeepTheirAlbums() {
        let index = AlbumArtistIndexBuilder.build(
            albums: [album("duet", title: "Duet", artistID: "group", artistName: "A＆B", songs: 4)],
            trackArtists: [], trackArtistsByID: [:],
            configuration: .init(separators: ["&"], protectedNames: [], displaySeparator: " / "),
            artistID: ArtistIdentityPolicy.groupingKey
        )
        #expect(index.artists.map(\.name) == ["A", "B"])
        #expect(index.artists.allSatisfy { $0.albumCount == 1 && $0.songCount == 4 })
        #expect(index.albumIDsByAlbumOnlyArtistID == ["a": ["duet"], "b": ["duet"]])
    }

    @Test("Protected names and source-backed groups remain single artists")
    func genuineGroupsKeepTheirIdentity() {
        let knownGroup = artist("native-band", "Vale & Sol", albums: 1, songs: 3)
        let index = AlbumArtistIndexBuilder.build(
            albums: [
                album("native", title: "Native", artistID: knownGroup.id, artistName: knownGroup.name, songs: 3),
                album("protected", title: "Protected", artistID: "xyzw", artistName: "XY/ZW", songs: 2),
                album("compilation", title: "Compilation", artistID: "various", artistName: "Various Artists", songs: 8)
            ],
            trackArtists: [knownGroup], trackArtistsByID: [knownGroup.id: knownGroup],
            configuration: .init(separators: ["&", "/"], protectedNames: ["XY/ZW"], displaySeparator: " / "),
            artistID: ArtistIdentityPolicy.groupingKey
        )
        #expect(Set(index.artists.map(\.name)) == ["XY/ZW", "Vale & Sol", "Various Artists"])
        #expect(index.albumIDsByAlbumOnlyArtistID == ["xyzw": ["protected"], "various": ["compilation"]])
    }

    @Test("Artist page albums split into releases and appearances, newest first")
    func artistAlbumShelvesPartition() {
        let albums = [
            Album(id: "old", title: "Debut", artistID: "jay", artistName: "Jay", year: 2000, songCount: 10),
            Album(id: "credited", title: "Duets", artistID: "pair", artistName: "Jay & Kim", year: 2010, songCount: 8),
            Album(id: "named", title: "Live 2", artistID: "other-id", artistName: " ＪＡＹ ", year: 2010, songCount: 12),
            Album(id: "named-10", title: "Live 10", artistID: "other-id", artistName: "jay", year: 2010, songCount: 12),
            Album(id: "undated", title: "Demos", artistID: "jay", artistName: "Jay", songCount: 3),
            Album(id: "hits", title: "Hits", artistID: "various", artistName: "Various Artists", year: 2015, songCount: 20),
            Album(id: "unrelated", title: "Other", artistID: "kim", artistName: "Kim", year: 2020, songCount: 9),
        ]
        let partition = ArtistAlbumShelfPolicy.partition(
            albums: albums,
            artistID: "jay",
            displayName: "Jay",
            songAlbumIDs: ["old", "hits"],
            isCredited: { $0.id == "credited" }
        )
        // 同一年按标题的自然顺序；没写年份的排最后。
        #expect(partition.releases.map(\.id) == ["credited", "named", "named-10", "old", "undated"])
        #expect(partition.appearsOn.map(\.id) == ["hits"])
        #expect(partition.albumCount == 6)

        let shelves = ArtistAlbumShelfPolicy.releaseShelves(partition.releases) { album in
            switch album.id {
            case "named", "named-10": return [.album, .live]
            case "undated": return [.singleEP]
            default: return [.album]
            }
        }
        #expect(shelves.map(\.category) == [.album, .singleEP, .live])
        #expect(shelves[0].albums.map(\.id) == ["credited", "named", "named-10", "old"])
        #expect(shelves[1].albums.map(\.id) == ["undated"])
        #expect(shelves[2].albums.map(\.id) == ["named", "named-10"])
        let none = ArtistAlbumShelfPolicy.releaseShelves([]) { _ in [.album] }
        #expect(none.isEmpty)
    }

    @Test("Artist releases compare known dates first and break ties independently of scan order")
    func artistReleasePrecisionAndTies() throws {
        let albums = [
            Album(id: "june", title: "Album 1", artistID: "A", year: 2000),
            Album(id: "dec", title: "Album 2", artistID: "A", year: 200012),
            Album(id: "b", title: "Same", artistID: "A", year: 20001209, version: "B"),
            Album(id: "a", title: "Same", artistID: "A", year: 20001209, version: "A"),
            Album(id: "day", title: "Late", artistID: "A", year: 20001219),
            Album(id: "year", title: "A", artistID: "A", year: 2000),
            Album(id: "prior", title: "Older", artistID: "A", year: 19991231),
            Album(id: "unknown", title: "Newest in library", artistID: "A"),
        ]
        let dates = ["june": try #require(ArtistReleaseDate(year: 2000, month: 6))]
        let expected = ["day", "a", "b", "dec", "june", "year", "prior", "unknown"]
        for input in [albums, Array(albums.reversed())] {
            let partition = ArtistAlbumShelfPolicy.partition(
                albums: input, artistID: "A", displayName: "A", songAlbumIDs: [], isCredited: { _ in false }
            )
            #expect(partition.releases.first?.id == "day")
            let ordered = input.sorted { ArtistAlbumShelfPolicy.precedes($0, $1, dates: dates) }
            #expect(ordered.map(\.id) == expected)
        }
        #expect(ArtistReleaseDate(tag: 2000)?.text == "2000")
        #expect(ArtistReleaseDate(tag: 200002)?.text == "2000-02")
        #expect(ArtistReleaseDate(tag: 20000229)?.text == "2000-02-29")
        for invalid in [0, -1, 200013, 20000431, 19000229, 20010229, 20000600] {
            #expect(ArtistReleaseDate(tag: invalid) == nil)
        }
    }

    @Test("Short release filters preserve shelf order, ambiguous manual choices and overlapping live releases")
    func artistShortReleaseFilters() {
        let items = [
            Album(id: "manual", title: "Steps", songCount: 1),
            Album(id: "live", title: "Reprise - EP", songCount: 1),
            Album(id: "tag", title: "Other - EP", songCount: 5),
            Album(id: "single", title: "Morning (Single)", songCount: 3),
            Album(id: "ep", title: "远岸迷你专辑", songCount: 3),
        ]
        let shelves = ArtistAlbumShelfPolicy.releaseShelves(items) {
            $0.id == "live" ? [.singleEP, .live] : [.singleEP]
        }
        #expect(shelves.map(\.category) == [.singleEP, .live])
        #expect(shelves.last?.albums.map(\.id) == ["live"])
        let selection = ArtistShortReleases(albums: items, explicit: ["tag": [.single]])
        #expect(selection.filters == [.all, .single, .ep])
        #expect(selection.albums(items, showing: .all) == items)
        #expect(selection.albums(items, showing: .single).map(\.id) == ["tag", "single"])
        #expect(selection.albums(items, showing: .ep).map(\.id) == ["live", "ep"])
        let shorter = ArtistShortReleases(albums: [items[1], items[4]])
        #expect(shorter.filters == [.all])
        #expect(shorter.albums([items[1], items[4]], showing: .single).count == 2)
    }

    @Test("#470: structured multi-album-artist collaborations appear under Albums for every album artist while guests stay in Appears on")
    func structuredMultiAlbumArtistsAssignToEveryCreditedArtist() throws {
        let songs = [
            Song(
                id: "track-1", title: "Lampen aus Papier",
                albumTitle: "Lampen aus Papier 2",
                artistName: "Vexo MC • NOX Sampleta",
                sourceArtistNames: ["Vexo MC", "NOX Sampleta"],
                albumArtistName: "Vexo MC • NOX Sampleta",
                trackNumber: 1, duration: 180, fileFormat: .m4a,
                filePath: "/songs/1.m4a", sourceID: "navidrome",
                sourceAlbumArtistNames: ["Vexo MC", "NOX Sampleta"]
            ),
            Song(
                id: "track-2", title: "Solo Cut",
                albumTitle: "Lampen aus Papier 2",
                artistName: "Vexo MC",
                albumArtistName: "Vexo MC • NOX Sampleta",
                trackNumber: 2, duration: 190, fileFormat: .m4a,
                filePath: "/songs/2.m4a", sourceID: "navidrome",
                sourceAlbumArtistNames: ["Vexo MC", "NOX Sampleta"]
            ),
            Song(
                id: "track-3", title: "Guest Feature",
                albumTitle: "Lampen aus Papier 2",
                artistName: "Vexo MC • NOX Sampleta • Qzix",
                sourceArtistNames: ["Vexo MC", "NOX Sampleta", "Qzix"],
                albumArtistName: "Vexo MC • NOX Sampleta",
                trackNumber: 3, duration: 200, fileFormat: .m4a,
                filePath: "/songs/3.m4a", sourceID: "navidrome",
                sourceAlbumArtistNames: ["Vexo MC", "NOX Sampleta"]
            ),
        ]

        let derived = LibraryGroupingReference.computeAlbumsAndArtists(
            songs: songs,
            configuration: .defaultValue,
            unknownArtist: "Unknown Artist"
        )
        // Different track participants on the same album still stay grouped into one album.
        #expect(derived.albums.count == 1)
        let jointAlbum = try #require(derived.albums.first)
        #expect(jointAlbum.songCount == 3)
        #expect(jointAlbum.artistName == "Vexo MC • NOX Sampleta")
        #expect(jointAlbum.sourceArtistNames == ["Vexo MC", "NOX Sampleta"])

        let artistsByID = Dictionary(uniqueKeysWithValues: derived.artists.map { ($0.id, $0) })
        let index = AlbumArtistIndexBuilder.build(
            albums: derived.albums,
            trackArtists: derived.artists,
            trackArtistsByID: artistsByID,
            configuration: .defaultValue,
            artistID: { LibraryGroupingReference.hashID(ArtistIdentityPolicy.groupingKey($0)) }
        )
        #expect(Set(index.artists.map(\.name)) == ["Vexo MC", "NOX Sampleta"])
        #expect(index.albumIDsByAlbumOnlyArtistID.isEmpty)

        let vexoID = LibraryGroupingReference.hashID(ArtistIdentityPolicy.groupingKey("Vexo MC"))
        let noxID = LibraryGroupingReference.hashID(ArtistIdentityPolicy.groupingKey("NOX Sampleta"))
        let qzixID = LibraryGroupingReference.hashID(ArtistIdentityPolicy.groupingKey("Qzix"))

        let vexoPartition = ArtistAlbumShelfPolicy.partition(
            albums: derived.albums, artistID: vexoID, displayName: "Vexo MC",
            songAlbumIDs: [jointAlbum.id],
            isCredited: { index.albumIDsByArtistID[vexoID]?.contains($0.id) == true }
        )
        let noxPartition = ArtistAlbumShelfPolicy.partition(
            albums: derived.albums, artistID: noxID, displayName: "NOX Sampleta",
            songAlbumIDs: [jointAlbum.id],
            isCredited: { index.albumIDsByArtistID[noxID]?.contains($0.id) == true }
        )
        let qzixPartition = ArtistAlbumShelfPolicy.partition(
            albums: derived.albums, artistID: qzixID, displayName: "Qzix",
            songAlbumIDs: [jointAlbum.id],
            isCredited: { index.albumIDsByArtistID[qzixID]?.contains($0.id) == true }
        )

        #expect(vexoPartition.releases.map(\.id) == [jointAlbum.id])
        #expect(vexoPartition.appearsOn.isEmpty)
        #expect(noxPartition.releases.map(\.id) == [jointAlbum.id])
        #expect(noxPartition.appearsOn.isEmpty)
        #expect(qzixPartition.releases.isEmpty)
        #expect(qzixPartition.appearsOn.map(\.id) == [jointAlbum.id])
    }

    @Test("Inferred album grouping preserves multi-participant albums without leaking overridden source album artists")
    func inferredAlbumArtistDoesNotPromoteGuestSourceAlbumArtists() throws {
        let songs = [
            Song(
                id: "ost-1", title: "Theme",
                albumTitle: "Game OST",
                artistName: "Composer A",
                albumArtistName: "Various Artists",
                trackNumber: 1, duration: 120, fileFormat: .flac,
                filePath: "/ost/1.flac", sourceID: "local"
            ),
            Song(
                id: "ost-2", title: "Collab Track",
                albumTitle: "Game OST",
                artistName: "Composer B & Composer C",
                sourceArtistNames: ["Composer B", "Composer C"],
                albumArtistName: "Composer B & Composer C",
                trackNumber: 2, duration: 130, fileFormat: .flac,
                filePath: "/ost/2.flac", sourceID: "local",
                sourceAlbumArtistNames: ["Composer B", "Composer C"]
            ),
        ]
        // Folder authority infers "Various Artists" for ost-2 (since ost-1 has the sole explicit album artist).
        let otherFolder = Song(
            id: "other-1", title: "Other",
            albumTitle: "Other", artistName: "Other",
            duration: 60, fileFormat: .flac,
            filePath: "/other/1.flac", sourceID: "local"
        )
        let derived = LibraryGroupingReference.computeAlbumsAndArtists(
            songs: songs + [otherFolder],
            configuration: .defaultValue,
            unknownArtist: "Unknown Artist"
        )
        let ost = try #require(derived.albums.first { $0.title == "Game OST" })
        #expect(ost.songCount == 2)
        #expect(ost.artistName == "Various Artists")
        #expect(ost.sourceArtistNames == nil)
    }

    @Test("Legacy bullet display fallback only splits known track artists and never splits Chinese middle dots")
    func legacyBulletDisplayFallbackProtectsChineseMidDotAndUnknownGroups() {
        let vexo = artist("vexo", "Vexo MC", albums: 0, songs: 3)
        let nox = artist("nox", "NOX Sampleta", albums: 0, songs: 3)
        let nora = artist("nora", "诺拉·示例", albums: 1, songs: 4)
        let trackArtists = [vexo, nox, nora]
        let byID = Dictionary(uniqueKeysWithValues: trackArtists.map { ($0.id, $0) })

        let albums = [
            album("joint", title: "Lampen aus Papier", artistID: "vexo • nox", artistName: "Vexo MC • NOX Sampleta", songs: 10),
            album("unknown-pair", title: "Mystery", artistID: "vexo • ghost", artistName: "Vexo MC • Ghost", songs: 5),
            album("nora-lp", title: "Sample Days", artistID: "nora", artistName: "诺拉·示例", songs: 4),
            album("nora-album-only", title: "Second Sample", artistID: "诺拉·示例", artistName: "诺拉·示例", songs: 2),
        ]

        let index = AlbumArtistIndexBuilder.build(
            albums: albums,
            trackArtists: trackArtists,
            trackArtistsByID: byID,
            configuration: .defaultValue,
            artistID: { name in
                switch name {
                case "Vexo MC": return "vexo"
                case "NOX Sampleta": return "nox"
                case "诺拉·示例": return "nora"
                default: return ArtistIdentityPolicy.groupingKey(name)
                }
            }
        )
        #expect(index.albumIDsByArtistID["vexo"] == ["joint"])
        #expect(index.albumIDsByArtistID["nox"] == ["joint"])
        #expect(index.albumIDsByArtistID["vexo • nox"] == nil)
        #expect(index.albumIDsByAlbumOnlyArtistID["vexo • ghost"] == ["unknown-pair"])
        #expect(index.albumIDsByArtistID["nora"] == ["nora-lp"])
    }

    private func album(_ id: String, title: String, artistID: String?, artistName: String?, songs: Int) -> Album {
        Album(id: id, title: title, artistID: artistID, artistName: artistName, songCount: songs)
    }
}
