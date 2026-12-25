import Foundation
import Testing
@testable import PrimuseKit

/// 已经在手上的歌该不该列出来:源没停用、文件夹没标成「不放进资料库」。答案与目录的可见范围相同。
@Suite("Library song visibility")
struct LibrarySongVisibilityTests {
    private static let nas = MusicSource(id: "nas", name: "nas", type: .smb)

    private func rules(_ tags: [String: ListeningContentKind]) -> SpokenWordFolderRules {
        SpokenWordFolderRules(folderTags: ["nas": tags], sources: [LibraryFolderSourceDescriptor(source: Self.nas)])
    }

    private func song(_ id: String, _ path: String, source: String = "nas") -> Song {
        Song(id: id, title: id, duration: 60, fileFormat: .flac, filePath: path, sourceID: source)
    }

    @Test("A disabled source or an excluded folder hides a song; everything else is shown")
    func shows() {
        let visibility = LibrarySongVisibility(
            disabledSourceIDs: ["usb"], exclusions: rules(["/Samples": .excluded, "/Samples/Set": .music])
        )
        #expect(!visibility.showsEverything)
        #expect(visibility.shows(song("1", "/Music/1.flac")))
        #expect(!visibility.shows(song("2", "/Samples/2.flac")))
        #expect(visibility.shows(song("3", "/Samples/Set/3.flac")))
        #expect(!visibility.shows(song("4", "/Music/4.flac", source: "usb")))
        #expect(visibility.shows(song("5", "/Samples/5.flac", source: "other")))
    }

    @Test("Without disabled sources and without such a folder nothing has to be checked song by song")
    func showsEverything() {
        #expect(LibrarySongVisibility().showsEverything)
        let books = LibrarySongVisibility(exclusions: rules(["/Books": .spokenWord]))
        #expect(books.showsEverything, "other folder tags hide nothing")
        #expect(books.exclusions == nil)
        #expect(books.shows(song("1", "/Books/1.flac")))
        #expect(!LibrarySongVisibility(disabledSourceIDs: ["usb"]).showsEverything)
    }

    @Test("Two snapshots are equal when they hide the same songs, so rows filtered with one need not be asked again")
    func equality() {
        let samples = LibrarySongVisibility(disabledSourceIDs: ["usb"], exclusions: rules(["/Samples": .excluded]))
        #expect(samples == LibrarySongVisibility(disabledSourceIDs: ["usb"], exclusions: rules(["/Samples": .excluded])))
        #expect(samples != LibrarySongVisibility(disabledSourceIDs: [], exclusions: rules(["/Samples": .excluded])))
        #expect(samples != LibrarySongVisibility(disabledSourceIDs: ["usb"], exclusions: rules(["/Loops": .excluded])))
        #expect(samples != LibrarySongVisibility(disabledSourceIDs: ["usb"]))
        #expect(LibrarySongVisibility(exclusions: rules(["/Books": .spokenWord])) == LibrarySongVisibility(), "other tags hide nothing")
    }

    @Test("The answer is the one the catalog's visible scope gives, song by song")
    func matchesTheCatalog() throws {
        let tags = rules(["/Samples": .excluded, "/Samples/Set": .music])
        let temporary = try TemporaryCatalog()
        try temporary.catalog.setGroupingConfiguration(
            LibraryGroupingConfiguration(classification: SpokenWordClassificationInputs(folderRules: tags))
        )
        let songs = [
            song("1", "/Music/1.flac"), song("2", "/Samples/2.flac"), song("3", "/Samples/Set/3.flac"),
            song("4", "/Samples/Deep/4.flac"), song("5", "/Samples/5.flac", source: "usb"), song("6", "/Music/6.flac", source: "usb"),
        ]
        try temporary.catalog.apply(upserts: songs)
        for disabled in [[], ["usb"], ["nas"]] as [Set<String>] {
            try temporary.catalog.setSourcesEnabled(enabling: ["nas", "usb"].filter { !disabled.contains($0) }, disabling: disabled)
            let visibility = LibrarySongVisibility(disabledSourceIDs: disabled, exclusions: tags)
            let listed = try temporary.catalog.songIDs(songs.map(\.id), inScope: .visible)
            #expect(Set(songs.filter(visibility.shows).map(\.id)) == listed, "disabled \(disabled)")
        }
    }
}
