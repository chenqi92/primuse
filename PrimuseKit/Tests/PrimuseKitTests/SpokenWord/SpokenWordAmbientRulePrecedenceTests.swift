import Foundation
import Testing
@testable import PrimuseKit

/// 「自动归为环境音」的规则在分类里的位置:单曲更正 > 目录 / 整源 / 分库标签 > 规则 > 文件推断;
/// 规则只能把歌归进环境音,「单独归类环境音」关着时不看。
@Suite("Ambient rules in classification")
struct SpokenWordAmbientRulePrecedenceTests {
    private func descriptor(_ id: String, _ type: MusicSourceType) -> LibraryFolderSourceDescriptor {
        LibraryFolderSourceDescriptor(source: MusicSource(id: id, name: id, type: type))
    }

    /// 标题里有 rain 的歌。
    private let rainRule = AmbientSoundRules(groups: [
        SmartPlaylistRuleGroup(rules: [SmartPlaylistRule(field: .title, op: .contains, value: "rain")]),
    ])

    private func song(
        _ id: String, title: String = "Heavy Rain", path: String = "/Music/a.flac",
        genre: String? = nil, source: String = "nas", serverLibraryID: String? = nil
    ) -> Song {
        var song = Song(id: id, title: title, duration: 600, fileFormat: .flac, filePath: path, sourceID: source, genre: genre)
        song.serverLibraryID = serverLibraryID
        return song
    }

    private func inputs(
        overrides: [String: ListeningContentKind] = [:],
        folderRules: SpokenWordFolderRules = .empty,
        separatesAmbient: Bool = true
    ) -> SpokenWordClassificationInputs {
        SpokenWordClassificationInputs(
            overrides: overrides, folderRules: folderRules, separatesAmbient: separatesAmbient, ambientRules: rainRule
        )
    }

    @Test("A matching song becomes ambient; a song the rule does not match keeps its usual kind")
    func ruleAppliesToUntaggedSongs() {
        let inputs = inputs()
        #expect(inputs.kind(of: song("a")) == .ambient)
        #expect(inputs.kind(of: song("b", title: "Sunny Day")) == .music)
        #expect(inputs.kind(of: song("c", title: "Chapter 1", path: "/Music/book.m4b")) == .spokenWord)
        #expect(inputs.matchesAmbientRules(song("a")))
    }

    @Test("Per-song corrections win over the rule, including an explicit music mark")
    func correctionsWin() {
        let inputs = inputs(overrides: ["music": .music, "book": .spokenWord, "pod": .podcast, "amb": .ambient])
        #expect(inputs.kind(of: song("music")) == .music)
        #expect(inputs.kind(of: song("book")) == .spokenWord)
        #expect(inputs.kind(of: song("pod")) == .podcast)
        #expect(inputs.kind(of: song("amb", title: "No Match")) == .ambient)
    }

    @Test("Folder, whole-source and server-library tags win over the rule, an explicit music folder too")
    func tagsWin() {
        let folders = SpokenWordFolderRules(
            folderTags: ["nas": ["/Music Only": .music, "/Books": .spokenWord, "/Pods": .podcast]],
            sources: [descriptor("nas", .smb)]
        )
        let tagged = inputs(folderRules: folders)
        #expect(tagged.kind(of: song("m", path: "/Music Only/rain.flac")) == .music)
        #expect(tagged.kind(of: song("b", path: "/Books/rain.mp3")) == .spokenWord)
        #expect(tagged.kind(of: song("p", path: "/Pods/rain.mp3")) == .podcast)
        #expect(tagged.kind(of: song("u", path: "/Other/rain.flac")) == .ambient)

        let library = SpokenWordFolderRules(
            folderTags: ["jf": [SpokenWordFolderTag.libraryPath(libraryID: "music"): .music]],
            sources: [descriptor("jf", .jellyfin)]
        )
        #expect(inputs(folderRules: library).kind(of: song("j", source: "jf", serverLibraryID: "music")) == .music)
        #expect(inputs(folderRules: library).kind(of: song("k", source: "jf", serverLibraryID: "other")) == .ambient)

        let declared = SpokenWordFolderRules(
            folders: [:], sources: [descriptor("abs", .audiobookshelf)], declaredSpokenWordSourceIDs: ["abs"]
        )
        #expect(inputs(folderRules: declared).kind(of: song("abs", source: "abs")) == .spokenWord)
    }

    @Test("The rule wins over what the file says: an m4b or an audiobook genre that matches becomes ambient")
    func ruleBeatsInference() {
        let inputs = inputs()
        #expect(inputs.kind(of: song("x", path: "/Music/rain.m4b")) == .ambient)
        #expect(inputs.kind(of: song("y", genre: "Audiobook")) == .ambient)
        #expect(inputs.inferredKind(of: song("y", genre: "Audiobook")) == .ambient)
    }

    @Test("With ambient sounds not separated the rule does nothing, but it stays in the inputs and comes back")
    func switchOff() {
        let off = inputs(separatesAmbient: false)
        #expect(off.kind(of: song("a")) == .music)
        #expect(off.kind(of: song("b", genre: "Audiobook")) == .spokenWord)
        #expect(!off.matchesAmbientRules(song("a")))
        #expect(off.ambientRules == rainRule)
        var on = off
        on.separatesAmbient = true
        #expect(on.kind(of: song("a")) == .ambient)
    }

    @Test("Inference counts the rule, so marking a matching song as music stores an explicit correction")
    func inferredKindCountsTheRule() {
        let inputs = inputs()
        let next = ListeningContentKind.music
        let inferred = inputs.inferredKind(of: song("a"))
        let stored: ListeningContentKind? = next == inferred ? nil : next
        #expect(stored == .music)
        var corrected = inputs
        corrected.overrides["a"] = .music
        #expect(corrected.kind(of: song("a")) == .music)
    }

    @Test("Without rules the whole-song entry points classify exactly like the field-based ones")
    func noRulesSameAsBefore() {
        let folders = SpokenWordFolderRules(folders: ["nas": ["/Books"]], sources: [descriptor("nas", .smb)])
        let plain = SpokenWordClassificationInputs(overrides: ["forced": .podcast], folderRules: folders)
        #expect(plain.ambientRules == .empty)
        var verdicts: [String: ListeningContentKind] = [:]
        for id in ["plain", "forced"] {
            for path in ["/Books/a.mp3", "/Music/a.m4b", "/Music/a.flac"] {
                for genre in [nil, "Audiobook", "Rock", "Ambient", "Podcast"] as [String?] {
                    let song = song(id, path: path, genre: genre)
                    let expected = plain.kind(songID: id, sourceID: "nas", filePath: path, genre: genre)
                    #expect(plain.kind(of: song) == expected)
                    #expect(plain.kind(of: song, genreVerdicts: &verdicts) == expected)
                    #expect(plain.inferredKind(of: song) == plain.inferredKind(sourceID: "nas", filePath: path, genre: genre))
                }
            }
        }
    }

    @Test("The field-based entry points, used where there is no whole song, do not see the rule")
    func fieldBasedIgnoresRules() {
        let inputs = inputs()
        #expect(inputs.kind(songID: "a", sourceID: "nas", filePath: "/Music/rain.flac", genre: nil) == .music)
    }

    @Test("Rules are part of the inputs the library compares")
    func rulesChangeTheInputs() {
        var changed = SpokenWordClassificationInputs.empty
        changed.ambientRules = rainRule
        #expect(changed != .empty)
    }
}
