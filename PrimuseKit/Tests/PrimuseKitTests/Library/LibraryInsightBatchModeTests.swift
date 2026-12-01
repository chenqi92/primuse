import Testing
@testable import PrimuseKit

struct LibraryInsightBatchModeTests {
    @Test func modesReportCapabilitiesAndDefaults() {
        #expect(LibraryInsightBatchMode.defaultMode(aiAvailable: true) == .publicSourcesThenAI)
        #expect(LibraryInsightBatchMode.defaultMode(aiAvailable: false) == .publicSourcesOnly)

        #expect(LibraryInsightBatchMode.publicSourcesThenAI.usesPublicSources)
        #expect(LibraryInsightBatchMode.publicSourcesThenAI.usesAI)

        #expect(LibraryInsightBatchMode.publicSourcesOnly.usesPublicSources)
        #expect(!LibraryInsightBatchMode.publicSourcesOnly.usesAI)

        #expect(!LibraryInsightBatchMode.aiOnly.usesPublicSources)
        #expect(LibraryInsightBatchMode.aiOnly.usesAI)
    }
}
