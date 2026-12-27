import Foundation
import Testing
@testable import PrimuseKit

@Suite("Source content type choice")
struct SourceContentTypePolicyTests {
    private func descriptor(_ id: String, _ type: MusicSourceType) -> LibraryFolderSourceDescriptor {
        LibraryFolderSourceDescriptor(source: MusicSource(id: id, name: id, type: type))
    }

    @Test("Automatic is offered only where the source type does not declare its content")
    func automaticOption() {
        #expect(SourceContentTypePolicy.offersAutomatic(for: .navidrome))
        #expect(SourceContentTypePolicy.offersAutomatic(for: .smb))
        #expect(SourceContentTypePolicy.offersAutomatic(for: .jellyfin))
        #expect(!SourceContentTypePolicy.offersAutomatic(for: .audiobookshelf))
        #expect(!SourceContentTypePolicy.offersAutomatic(for: .tingReader))
    }

    @Test("Nothing stored shows automatic; stored kinds show as stored; declared sources show their kind")
    func initialWholeChoice() {
        #expect(SourceContentTypePolicy.initialWholeChoice(sourceType: .navidrome, storedWholeKind: nil) == nil)
        #expect(SourceContentTypePolicy.initialWholeChoice(sourceType: .navidrome, storedWholeKind: .music) == .music)
        #expect(SourceContentTypePolicy.initialWholeChoice(sourceType: .smb, storedWholeKind: .spokenWord) == .spokenWord)
        #expect(SourceContentTypePolicy.initialWholeChoice(sourceType: .webdav, storedWholeKind: .podcast) == .podcast)
        #expect(SourceContentTypePolicy.initialWholeChoice(sourceType: .audiobookshelf, storedWholeKind: nil) == .spokenWord)
        #expect(SourceContentTypePolicy.initialWholeChoice(sourceType: .audiobookshelf, storedWholeKind: .music) == .music)
        // 只有一个库时,那个库自己的标签比整源优先,一并显示在整源这一行。
        #expect(SourceContentTypePolicy.initialWholeChoice(
            sourceType: .navidrome, storedWholeKind: nil, mergedLibraryKind: .spokenWord
        ) == .spokenWord)
        #expect(SourceContentTypePolicy.initialWholeChoice(
            sourceType: .navidrome, storedWholeKind: .music, mergedLibraryKind: .spokenWord
        ) == .spokenWord)
        #expect(SourceContentTypePolicy.initialWholeChoice(
            sourceType: .navidrome, storedWholeKind: .podcast, mergedLibraryKind: nil
        ) == .podcast)
    }

    @Test("Automatic stores nothing and music is stored explicitly")
    func storedWholeKind() {
        #expect(SourceContentTypePolicy.storedWholeKind(for: nil, sourceType: .navidrome) == nil)
        #expect(SourceContentTypePolicy.storedWholeKind(for: .music, sourceType: .navidrome) == .music)
        #expect(SourceContentTypePolicy.storedWholeKind(for: .music, sourceType: .smb) == .music)
        #expect(SourceContentTypePolicy.storedWholeKind(for: .spokenWord, sourceType: .jellyfin) == .spokenWord)
        #expect(SourceContentTypePolicy.storedWholeKind(for: .podcast, sourceType: .navidrome) == .podcast)
        #expect(SourceContentTypePolicy.storedWholeKind(for: .ambient, sourceType: .local) == .ambient)
        // 有声明的源:选回声明的那种等于没存。
        #expect(SourceContentTypePolicy.storedWholeKind(for: .spokenWord, sourceType: .audiobookshelf) == nil)
        #expect(SourceContentTypePolicy.storedWholeKind(for: .music, sourceType: .audiobookshelf) == .music)
    }

    @Test("A single library is folded into the whole-source row unless it is excluded")
    func libraryRows() {
        #expect(!SourceContentTypePolicy.listsLibraryRows(libraryCount: 1, hasExcludedLibrary: false))
        #expect(SourceContentTypePolicy.listsLibraryRows(libraryCount: 1, hasExcludedLibrary: true))
        #expect(SourceContentTypePolicy.listsLibraryRows(libraryCount: 2, hasExcludedLibrary: false))
        #expect(SourceContentTypePolicy.listsLibraryRows(libraryCount: 0, hasExcludedLibrary: false))
    }

    @Test("Library rows follow the source unless chosen; music is stored explicitly")
    func libraryChoices() {
        let musicLib = ServerLibraryDescriptor(id: "m", name: "Music", kind: .music)
        let bookLib = ServerLibraryDescriptor(id: "b", name: "Books", kind: .audiobooks)
        #expect(ServerLibraryChoice.initialChoice(
            for: musicLib, sourceType: .navidrome, isExcluded: false, storedKind: nil, hasExplicitDecision: false
        ) == .followSource)
        // 老版本选「音乐」存成空、只记了定过:现在显示为跟随来源,效果一样。
        #expect(ServerLibraryChoice.initialChoice(
            for: bookLib, sourceType: .navidrome, isExcluded: false, storedKind: nil, hasExplicitDecision: true
        ) == .followSource)
        #expect(ServerLibraryChoice.initialChoice(
            for: musicLib, sourceType: .navidrome, isExcluded: false, storedKind: .music, hasExplicitDecision: true
        ) == .music)
        #expect(ServerLibraryChoice.initialChoice(
            for: musicLib, sourceType: .audiobookshelf, isExcluded: false, storedKind: nil, hasExplicitDecision: false
        ) == .followSource)
        #expect(ServerLibraryChoice.initialChoice(
            for: musicLib, sourceType: .navidrome, isExcluded: true, storedKind: .music, hasExplicitDecision: true
        ) == .excluded)

        #expect(ServerLibraryChoice.followSource.storedLibraryKind == nil)
        #expect(ServerLibraryChoice.excluded.storedLibraryKind == nil)
        #expect(ServerLibraryChoice.music.storedLibraryKind == .music)
        #expect(ServerLibraryChoice.spokenWord.storedLibraryKind == .spokenWord)
        #expect(ServerLibraryChoice.ambient.storedLibraryKind == .ambient)
    }

    @Test("Whole-source music beats genre and m4b; library tags and per-song marks still win")
    func musicChoiceForcesTheSource() {
        let audiobookSong = (path: "/songs/abc.m4b", genre: "Pop; Spoken Word")
        let speechSong = (path: "/songs/def.mp3", genre: "钢琴小品")

        let automatic = SpokenWordClassificationInputs(folderRules: SpokenWordFolderRules(
            folderTags: [:], sources: [descriptor("nd", .navidrome)]
        ))
        #expect(automatic.kind(songID: "a", sourceID: "nd", filePath: audiobookSong.path, genre: audiobookSong.genre) == .spokenWord)
        #expect(automatic.kind(songID: "d", sourceID: "nd", filePath: speechSong.path, genre: speechSong.genre) == .spokenWord)

        let wholeMusic = SourceContentTypePolicy.storedWholeKind(for: .music, sourceType: .navidrome)
        #expect(wholeMusic == .music)
        let rules = SpokenWordFolderRules(
            folderTags: ["nd": [
                SpokenWordFolderTag.wholeSourcePath: .music,
                SpokenWordFolderTag.libraryPath(libraryID: "books"): .spokenWord,
            ]],
            sources: [descriptor("nd", .navidrome)]
        )
        let inputs = SpokenWordClassificationInputs(overrides: ["marked": .spokenWord], folderRules: rules)
        var verdicts: [String: ListeningContentKind] = [:]
        for (songID, library, path, genre, expected) in [
            // 不在库标签里的(跟随来源或没对上库的歌)都按整源的音乐算。
            ("a", nil, audiobookSong.path, audiobookSong.genre, ListeningContentKind.music),
            ("d", nil, speechSong.path, speechSong.genre, .music),
            ("a2", "music", audiobookSong.path, audiobookSong.genre, .music),
            // 库标签比整源优先。
            ("b", "books", speechSong.path, nil, .spokenWord),
            // 单首标过的比库与整源都优先。
            ("marked", nil, speechSong.path, nil, .spokenWord),
        ] as [(String, String?, String, String?, ListeningContentKind)] {
            #expect(inputs.kind(songID: songID, sourceID: "nd", filePath: path, genre: genre, serverLibraryID: library) == expected)
            #expect(inputs.kind(
                songID: songID, sourceID: "nd", filePath: path, genre: genre, serverLibraryID: library, genreVerdicts: &verdicts
            ) == expected)
        }
    }

    @Test("Conflicting per-song overrides are scoped to the chosen library, source or folder without touching nested tags")
    func conflictingOverrides() {
        let locations = [
            LibrarySongOverrideLocation(id: "ep-1", filePath: "/tingreader/books/b1/chapters/1.m4a", serverLibraryID: "lib-meditation"),
            LibrarySongOverrideLocation(id: "ep-2", filePath: "/tingreader/books/b1/chapters/2.m4a", serverLibraryID: "lib-meditation"),
            LibrarySongOverrideLocation(id: "ep-3", filePath: "/tingreader/books/b2/chapters/1.m4a", serverLibraryID: "lib-noise"),
            LibrarySongOverrideLocation(id: "ep-4", filePath: "/tingreader/books/b3/chapters/1.m4a", serverLibraryID: "lib-skipped"),
        ]
        let overrides: [String: ListeningContentKind] = [
            "ep-1": .ambient,
            "ep-2": .podcast,
            "ep-3": .ambient,
            "ep-4": .ambient,
        ]
        let choices: [String: ServerLibraryChoice] = [
            "lib-meditation": .podcast,
            "lib-noise": .ambient,
            "lib-skipped": .excluded,
        ]

        #expect(SourceContentTypePolicy.conflictingOverrideSongIDs(
            in: locations,
            perSongOverrides: overrides,
            sourceType: .tingReader,
            wholeChoice: .podcast,
            mergesSingleLibrary: false,
            libraryChoices: choices
        ) == ["ep-1"])

        #expect(SourceContentTypePolicy.conflictingOverrideSongIDs(
            forLibraryID: "lib-meditation",
            choice: .podcast,
            in: locations,
            perSongOverrides: overrides,
            sourceType: .tingReader,
            wholeChoice: .podcast
        ) == ["ep-1"])

        let folderLocations = [
            LibrarySongOverrideLocation(id: "f1", filePath: "/Audio/Show/01.mp3"),
            LibrarySongOverrideLocation(id: "f2", filePath: "/Audio/Show/Rain/02.mp3"),
            LibrarySongOverrideLocation(id: "f3", filePath: "/Other/03.mp3"),
        ]
        let folderOverrides: [String: ListeningContentKind] = [
            "f1": .ambient,
            "f2": .ambient,
            "f3": .ambient,
        ]
        let nas = descriptor("nas", .smb)
        // 子文件夹 `/Audio/Show/Rain` 自己有标签时不随外层 `/Audio/Show` 被误清。
        #expect(SourceContentTypePolicy.conflictingDirectoryOverrideSongIDs(
            folderPath: "/Audio/Show",
            chosenKind: .podcast,
            descriptor: nas,
            existingFolderTags: ["/Audio/Show": .podcast, "/Audio/Show/Rain": .ambient],
            in: folderLocations,
            perSongOverrides: folderOverrides
        ) == ["f1"])
    }
}
