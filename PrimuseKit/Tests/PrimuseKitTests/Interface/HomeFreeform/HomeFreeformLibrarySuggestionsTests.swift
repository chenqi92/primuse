import Foundation
import Testing
@testable import PrimuseKit

@Suite("Home freeform suggestions come from the user's own library")
struct HomeFreeformLibrarySuggestionsTests {
    private func genre(_ id: String, _ name: String, _ count: Int) -> LibraryGenre {
        LibraryGenre(id: id, name: name, songCount: count, albumCount: 1, representativeSongIDs: [])
    }

    @Test("Languages, genres, and decades alternate by song count and skip duplicates, blanks, and tiny buckets")
    func suggestionsInterleaveAndFilter() {
        let suggestions = HomeFreeformLibrarySuggestionPolicy.suggestions(
            languages: [
                LibraryFreeformTagBucket(value: "国语", songCount: 300),
                LibraryFreeformTagBucket(value: "粤语", songCount: 120),
                LibraryFreeformTagBucket(value: "  ", songCount: 90),
                LibraryFreeformTagBucket(value: "Tagalog", songCount: 2),
            ],
            genres: [
                genre("g-folk", "民谣", 80),
                genre("g-cantonese", "粤语", 400),
                genre("g-rock", "Rock", 200),
            ],
            decades: [
                LibraryFreeformTagBucket(value: "1990", songCount: 150),
                LibraryFreeformTagBucket(value: "1995", songCount: 150),
                LibraryFreeformTagBucket(value: "2010", songCount: 60),
            ]
        )
        #expect(suggestions.map(\.id) == [
            "language:国语", "genre:g-rock", "decade:1990",
            "language:粤语", "genre:g-folk", "decade:2010",
        ])
        #expect(suggestions[1].title == "Rock")
        #expect(suggestions[2].title == "1990s")
        #expect(HomeFreeformLibrarySuggestionPolicy.suggestions(languages: [], genres: [], decades: [], limit: 0).isEmpty)

        let limited = HomeFreeformLibrarySuggestionPolicy.suggestions(
            languages: [LibraryFreeformTagBucket(value: "国语", songCount: 300)],
            genres: [genre("g-rock", "Rock", 200), genre("g-jazz", "Jazz", 100)],
            decades: [],
            limit: 2
        )
        #expect(limited.map(\.id) == ["language:国语", "genre:g-rock"])
    }

    @Test("Suggestions turn into the matching block sources and curated tiles")
    func sourcesAndEntries() {
        let language = HomeFreeformLibrarySuggestion(kind: .language, value: "粤语", songCount: 10)
        let genre = HomeFreeformLibrarySuggestion(kind: .genre, value: "Rock", targetID: "g-rock", songCount: 10)
        let decade = HomeFreeformLibrarySuggestion(kind: .decade, value: "1990", songCount: 10)
        #expect(language.source() == .tagValue(field: .language, value: "粤语", granularity: .songs))
        #expect(genre.source(granularity: .albums) == .genre(genreID: "g-rock", genreName: "Rock", granularity: .albums))
        #expect(decade.source() == .tagValue(field: .decade, value: "1990", granularity: .songs))
        #expect(genre.curatedEntry().kind == .genre)
        #expect(genre.curatedEntry().targetID == "g-rock")
        #expect(decade.curatedEntry().kind == .decade)
        #expect(decade.curatedEntry().targetID == "1990")
        #expect(language.tintHex == HomeFreeformLibrarySuggestion(kind: .language, value: "粤语", songCount: 99).tintHex)
        #expect(HomeFreeformLibrarySuggestionPolicy.palette.contains(language.tintHex))

        let block = language.makeBlock(style: .compactCards)
        #expect(block.title == "粤语")
        #expect(block.displayStyle == .compactCards)
        #expect(block.itemLimit == HomeFreeformPolicy.defaultItemLimit(for: .compactCards))
    }

    @Test("The starter scheme is built from the library and falls back to feeds when nothing is tagged")
    func starterBlocks() {
        let suggestions = [
            HomeFreeformLibrarySuggestion(kind: .language, value: "国语", songCount: 300),
            HomeFreeformLibrarySuggestion(kind: .decade, value: "1990", songCount: 200),
            HomeFreeformLibrarySuggestion(kind: .genre, value: "Rock", targetID: "g-rock", songCount: 100),
        ]
        let blocks = HomeFreeformLibrarySuggestionPolicy.makeStarterBlocks(
            suggestions: suggestions,
            categoriesTitle: "Library",
            recentlyPlayedTitle: "Recent",
            recentAlbumsTitle: "Albums"
        )
        #expect(blocks.count == 5)
        if case .curatedGroup(let entries) = blocks[0].source {
            #expect(entries.map(\.title) == ["国语", "1990s", "Rock"])
        } else {
            Issue.record("first starter block should be the library category tiles")
        }
        #expect(blocks[1].title == "国语")
        #expect(blocks[1].displayStyle == .compactCards)
        #expect(blocks[2].title == "Rock")
        #expect(blocks[2].displayStyle == .horizontalList)
        #expect(blocks[3].source == .dynamicFeed(.recentlyAddedAlbums))
        #expect(blocks[4].source == .dynamicFeed(.recentlyPlayed))

        let fallback = HomeFreeformLibrarySuggestionPolicy.makeStarterBlocks(
            suggestions: [],
            categoriesTitle: "Library",
            recentlyPlayedTitle: "Recent",
            recentAlbumsTitle: "Albums"
        )
        #expect(fallback.map(\.source) == [.dynamicFeed(.recentlyAddedAlbums), .dynamicFeed(.recentlyPlayed)])
    }

    @Test("Wide-canvas fields round-trip and default to automatic for older archives")
    func wideFieldsRoundTrip() throws {
        let block = HomeFreeformBlock(id: "b", displayStyle: .verticalList, wideSpan: .full, source: .dynamicFeed(.recentlyPlayed))
        var workspace = HomeFreeformWorkspace()
        let scheme = workspace.createScheme(name: "Wide", blocks: [block], wideArrangement: .twoColumns)
        let decoded = HomeFreeformWorkspace.decode(workspace.encoded())
        #expect(decoded.activeFreeformScheme?.wideArrangement == .twoColumns)
        #expect(decoded.activeFreeformScheme?.blocks.first?.wideSpan == .full)

        let copy = workspace.duplicateScheme(id: scheme.id, newName: "Copy")
        #expect(copy?.wideArrangement == .twoColumns)

        let legacy = #"{"activeMode":{"kind":"freeform","schemeID":"s"},"schemes":[{"id":"s","name":"Old","blocks":[{"id":"x","source":{"kind":"dynamicFeed","feedKind":"forYou"}}]}]}"#
        let old = HomeFreeformWorkspace.decode(legacy)
        #expect(old.activeFreeformScheme?.wideArrangement == .automatic)
        #expect(old.activeFreeformScheme?.blocks.first?.wideSpan == .automatic)
    }
}
