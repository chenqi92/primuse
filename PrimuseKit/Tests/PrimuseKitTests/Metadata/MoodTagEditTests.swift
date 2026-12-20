import Foundation
import Testing
@testable import PrimuseKit

struct MoodTagEditTests {
    @Test func pickingTagsKeepsFirstSpellingAndCanToggleValuesOff() {
        let values: [String?] = [nil, "Calm；Live, Acoustic", "ＣＡＬＭ; energetic; Night"]
        #expect(MoodTagEdit.suggestions(in: values, limit: 3) == ["Calm", "Live, Acoustic", "energetic"])
        #expect(MoodTagEdit.toggling("Energetic", in: "") == "Energetic")
        #expect(MoodTagEdit.toggling("Calm", in: "calm；Live") == "Live")
        #expect(MoodTagEdit.toggling("Live", in: "Live") == "")
    }

    @Test func addKeepsExistingValuesAndSkipsDuplicates() {
        #expect(MoodTagEdit.add.applied("Rainy Night", to: nil) == "Rainy Night")
        #expect(MoodTagEdit.add.applied("Rainy Night; Road Trip", to: "Calm") == "Calm; Rainy Night; Road Trip")
        #expect(MoodTagEdit.add.applied("calm；Road Trip", to: "Calm") == "Calm; Road Trip")
        // 加的都已经有了：原样返回，不改写分号和空格。
        #expect(MoodTagEdit.add.applied("CALM", to: "Calm;Rainy Night") == "Calm;Rainy Night")
    }

    @Test func removeDropsOnlyTheTypedValues() {
        #expect(MoodTagEdit.remove.applied("rainy night", to: "Calm; Rainy Night; Road Trip") == "Calm; Road Trip")
        #expect(MoodTagEdit.remove.applied("Calm", to: "Calm") == nil)
        #expect(MoodTagEdit.remove.applied("Sunrise", to: "Calm; Road Trip") == "Calm; Road Trip")
        #expect(MoodTagEdit.remove.applied("Sunrise", to: nil) == nil)
    }

    @Test func replaceSetsOrClearsTheWholeValue() {
        #expect(MoodTagEdit.replace.applied("Live Take; Road Trip", to: "Calm") == "Live Take; Road Trip")
        #expect(MoodTagEdit.replace.applied("  ", to: "Calm") == nil)
        #expect(MoodTagEdit.add.changesNothing(" ; "))
        #expect(!MoodTagEdit.replace.changesNothing(""))
        #expect(!MoodTagEdit.remove.changesNothing("Calm"))
    }

    @Test func moodIsACleanupFieldOnlyBatchEditsSet() {
        var song = TagCleanupSong(id: "s1", title: "Paper Lantern", mood: "Calm")
        #expect(song.value(of: .mood) == "Calm")
        TagCleanupPolicy.set(&song, .mood, "Calm; Rainy Night")
        #expect(song.mood == "Calm; Rainy Night")
        // 整理标签只看标题、艺人、专辑、流派等，不对情绪提建议。
        let proposals = TagCleanupPolicy.proposals(for: [TagCleanupSong(id: "s2", title: "Moss  Road", mood: "  Calm  ")], currentYear: 2026)
        #expect(!proposals.contains { $0.field == .mood })
    }
}
