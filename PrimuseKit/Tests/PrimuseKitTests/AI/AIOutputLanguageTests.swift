import Foundation
import Testing
@testable import PrimuseKit

@Suite("AI output language")
struct AIOutputLanguageTests {
    @Test("The interface language keeps the Chinese script and drops regions")
    func interfaceLanguage() {
        #expect(AIOutputLanguage.code(preferredLocalizations: ["es-MX"]) == "es")
        #expect(AIOutputLanguage.code(preferredLocalizations: ["zh-Hans"]) == "zh-Hans")
        #expect(AIOutputLanguage.code(preferredLocalizations: ["zh-Hant", "en"]) == "zh-Hant")
        #expect(AIOutputLanguage.code(preferredLocalizations: ["Base", "pt-BR"]) == "pt")
        #expect(AIOutputLanguage.code(preferredLocalizations: []) == "en")
    }

    @Test("Prompts name the language and its code")
    func promptNames() {
        #expect(AIOutputLanguage.promptName(for: "es-MX") == "Spanish (es)")
        #expect(AIOutputLanguage.promptName(for: "uk") == "Ukrainian (uk)")
        #expect(AIOutputLanguage.promptName(for: "zh-Hans").hasPrefix("Simplified Chinese (zh-Hans)"))
        #expect(AIOutputLanguage.promptName(for: "zh-Hant").hasPrefix("Traditional Chinese (zh-Hant)"))
        #expect(AIOutputLanguage.promptName(for: "zh-TW").hasPrefix("Traditional Chinese (zh-Hant)"))
        #expect(AIOutputLanguage.promptName(for: "eo") == "the language eo")
    }

    @Test("The language requirement closes the instructions")
    func requirementClosesInstructions() throws {
        let base = "Pick songs."
        let localized = AIOutputLanguage.instructions(base, languageCode: "es", fields: "every reason")
        #expect(localized.hasPrefix(base))
        let requirement = try #require(AIOutputLanguage.requirement(for: "es", fields: "every reason"))
        #expect(localized.hasSuffix(requirement))
        #expect(requirement.contains("write every reason only in Spanish (es)"))
        #expect(!requirement.contains("Chinese"))
        for missing in [nil, "", "  ", "auto"] {
            #expect(AIOutputLanguage.instructions(base, languageCode: missing, fields: "x") == base)
        }
    }

    @Test("Text written in another script is rejected")
    func rejectsOtherScripts() {
        // Reasons from #571: a Spanish interface received Chinese.
        #expect(!AIOutputLanguage.accepts("旋律流畅，非常适合驾车途中聆听的经典流行风格。", languageCode: "es"))
        #expect(!AIOutputLanguage.accepts("延续 Linkin Park 的硬核风格", languageCode: "es"))
        #expect(!AIOutputLanguage.accepts("爽やかなロックで通勤にぴったり", languageCode: "zh-Hans"))
        #expect(!AIOutputLanguage.accepts("드라이브에 어울리는 곡", languageCode: "ja"))
        #expect(!AIOutputLanguage.accepts("适合开车时听", languageCode: "ko"))
        #expect(!AIOutputLanguage.accepts("适合开车时听", languageCode: "ru"))
    }

    @Test("Text in the requested script passes, names included")
    func acceptsMatchingScripts() {
        #expect(AIOutputLanguage.accepts("Toque de rock clásico en castellano.", languageCode: "es"))
        #expect(AIOutputLanguage.accepts("Balada suave de 宇多田ヒカル para relajarse", languageCode: "es"))
        #expect(AIOutputLanguage.accepts("适合 Red Hot Chili Peppers 的乐迷", languageCode: "zh-Hans"))
        #expect(AIOutputLanguage.accepts("東京の夜に似合うサウンド", languageCode: "ja"))
        #expect(AIOutputLanguage.accepts("Подходит для поездки", languageCode: "ru"))
        // Latin text cannot be told apart from names; the prompt handles it.
        #expect(AIOutputLanguage.accepts("Fits the current scene", languageCode: "zh-Hans"))
        #expect(AIOutputLanguage.accepts("1990s", languageCode: "es"))
        #expect(AIOutputLanguage.accepts("适合开车时听", languageCode: nil))
        #expect(AIOutputLanguage.accepts("适合开车时听", languageCode: "auto"))
        #expect(AIOutputLanguage.accepts("适合开车时听", languageCode: "eo"))
        #expect(AIOutputLanguage.filtered("适合开车时听", languageCode: "es") == "")
        #expect(AIOutputLanguage.filtered("Para conducir", languageCode: "es") == "Para conducir")
    }

    @Test("Stored results are reused only in the language they were written in")
    func cachedResults() {
        #expect(AIOutputLanguage.cachedResultMatches(storedLanguage: "es", current: "es"))
        #expect(AIOutputLanguage.cachedResultMatches(storedLanguage: "es-MX", current: "es"))
        #expect(!AIOutputLanguage.cachedResultMatches(storedLanguage: "zh-Hans", current: "es"))
        #expect(!AIOutputLanguage.cachedResultMatches(storedLanguage: "zh-Hans", current: "zh-Hant"))
        #expect(AIOutputLanguage.cachedResultMatches(storedLanguage: nil, legacyLanguage: "es-ES", current: "es"))
        #expect(!AIOutputLanguage.cachedResultMatches(storedLanguage: nil, legacyLanguage: "zh-Hans-CN", current: "es"))
        #expect(!AIOutputLanguage.cachedResultMatches(storedLanguage: nil, current: "es"))
    }

    @Test("Recommendations keep the songs but drop reasons in another script")
    func recommendationReasons() {
        let request = AIRecommendationRequest(
            scene: .driving, languageCode: "es", preferences: [],
            candidates: (0..<3).map { AIRecommendationCandidate(songID: "s\($0)", title: "Song \($0)", artist: "A\($0)") },
            maximumResults: 3, minimumResults: 1, unit: .mixed,
            albumCandidates: [AIRecommendationAlbumCandidate(albumKey: "a0", title: "Album", artist: "B", trackCount: 10)]
        )
        let plan = AIRecommendationPlan(summary: "适合开车的歌", selections: [
            AIRecommendationSelection(songID: "s0", reason: "节奏明快，带有浓郁的西班牙流行摇滚色彩。"),
            AIRecommendationSelection(songID: "s1", reason: "Ritmo alegre para la carretera."),
            AIRecommendationSelection(albumKey: "a0", reason: "高质量的流行专辑，旋律优美。"),
            AIRecommendationSelection(songID: "s2", reason: "  "),
        ]).normalized(for: request)
        #expect(plan.songSelections.map(\.songID) == ["s0", "s1"])
        #expect(plan.songSelections.map(\.reason) == ["", "Ritmo alegre para la carretera."])
        #expect(plan.albumSelections.map(\.reason) == [""])
        #expect(plan.summary.isEmpty)

        let chinese = AIRecommendationRequest(
            scene: .driving, languageCode: "zh-Hans", preferences: [],
            candidates: request.candidates, maximumResults: 3, minimumResults: 1
        )
        let kept = AIRecommendationPlan(summary: "适合开车", selections: [
            AIRecommendationSelection(songID: "s0", reason: "节奏明快"),
        ]).normalized(for: chinese)
        #expect(kept.summary == "适合开车")
        #expect(kept.songSelections.first?.reason == "节奏明快")
    }

    @Test("Chapter prompts name the requested language")
    func chapterInstructions() {
        let request = SpokenChapterGeneration.Request(title: "Book", language: "es-MX", lines: [])
        let instructions = SpokenChapterGeneration.localizedInstructions(for: request)
        #expect(instructions.hasPrefix(SpokenChapterGeneration.instructions))
        #expect(instructions.contains("the summary and every chapter title only in Spanish (es)"))
    }
}
