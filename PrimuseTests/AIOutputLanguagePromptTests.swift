import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 智能推荐的提示词结尾写明界面语言,别的文字系统写回来的推荐语不显示(#571)。
final class AIOutputLanguagePromptTests: XCTestCase {
    func testRecommendationPromptNamesTheInterfaceLanguageAndDropsChineseReasons() async throws {
        let recorder = PromptRecorder()
        let configuration = AIProviderPreset.appleOnDevice.applying(to: .init(isEnabled: true))
        let provider = OpenAICompatibleProvider(
            configuration: configuration,
            credentialStore: PromptTestCredentials(),
            appleIntelligence: .init(availability: { _ in .available }, generate: { _, instructions, _, _ in
                await recorder.record(instructions)
                return #"{"summary":"适合开车的歌","recommendations":[{"id":"c0","reason":"旋律流畅，非常适合驾车途中聆听。"},{"id":"c1","reason":"Ritmo alegre para la carretera."}]}"#
            })
        )
        let request = AIRecommendationRequest(
            scene: .driving,
            languageCode: "es",
            preferences: [],
            candidates: [
                AIRecommendationCandidate(songID: "song-0", title: "Mi muestra en la ventana", artist: "La Muestra Única"),
                AIRecommendationCandidate(songID: "song-1", title: "Un sueño de prueba", artist: "Don Prueba"),
            ],
            maximumResults: 2,
            minimumResults: 1
        )

        let plan = try await provider.recommendations(request)

        XCTAssertEqual(plan.songSelections.map(\.songID), ["song-0", "song-1"])
        XCTAssertEqual(plan.songSelections.map(\.reason), ["", "Ritmo alegre para la carretera."])
        XCTAssertEqual(plan.summary, "")
        let recorded = await recorder.instructions
        let instructions = try XCTUnwrap(recorded.first)
        let requirement = try XCTUnwrap(
            AIOutputLanguage.requirement(for: "es", fields: "the summary and every reason")
        )
        XCTAssertTrue(instructions.hasSuffix(requirement))
        XCTAssertTrue(instructions.contains("only in Spanish (es)"))
        XCTAssertFalse(instructions.contains("Chinese"))
    }

    func testRecommendationLanguageFollowsTheBundleLocalization() {
        XCTAssertEqual(
            AIRecommendationContextBuilder.recommendationLanguageCode,
            AIOutputLanguage.code(preferredLocalizations: Bundle.main.preferredLocalizations)
        )
    }
}

private actor PromptRecorder {
    var instructions: [String] = []
    func record(_ value: String) { instructions.append(value) }
}

private actor PromptTestCredentials: AICredentialStoring {
    func lookupAPIKey(configuration: AIRemoteProviderConfiguration) -> AICredentialLookup { .notConfigured }
    func requireAPIKey(configuration: AIRemoteProviderConfiguration) throws -> String {
        throw AICredentialStoreError.persistenceFailed
    }
    func saveAPIKey(_ rawValue: String, configuration: AIRemoteProviderConfiguration) throws -> Bool { false }
    func deleteAPIKey(configuration: AIRemoteProviderConfiguration) throws {}
}
