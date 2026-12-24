import Foundation
import Testing
@testable import PrimuseKit

/// 「开始听」点亮一次要把整库走一遍:依据没变时重新打开 App 用上次记下的;依据变了、跨了一天、又听了一阵都不能再用。
@Suite("Saved listening lighting")
struct SavedListeningLightingTests {
    private typealias Saved = SavedListeningLighting
    private static let now = Date(timeIntervalSince1970: 1_798_000_000)
    private static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }
    private static let intents: [ListeningIntent] = [.builtIn(.jazz), .builtIn(.calm)]

    private static func song(_ index: Int, genre: String = "Jazz") -> Song {
        Song(
            id: "lit-\(index)", title: "Harbor \(index)", albumTitle: "Paper Tides", artistName: "Mira Sol", duration: 200,
            fileFormat: .flac, filePath: "/Paper Tides/\(index).flac", sourceID: "shelf", genre: genre
        )
    }

    private static func light(_ catalog: LibraryCatalog, history: Int = 40) throws -> Saved {
        let inputs = try Saved.Inputs(catalog: catalog, intents: intents, curatedIntents: [])
        let availability = try #require(try ListeningIntentEngine.availability(
            catalog: catalog, scope: .visibleMusic, intents: intents,
            history: ListeningHistoryIndex(events: [], now: now), libraryGeneration: 7, isCancelled: { false }
        ))
        return Saved(inputs: inputs, historyCount: history, availability: availability, personal: [.builtIn(.focus)], profileFingerprint: "s3")
    }

    private static func load(
        _ catalog: LibraryCatalog, intents: [ListeningIntent] = intents, curated: [ListeningIntent] = [], history: Int = 40,
        now: Date = now
    ) throws -> Saved? {
        Saved.load(
            from: catalog, inputs: try .init(catalog: catalog, intents: intents, curatedIntents: curated),
            historyCount: history, historyGrowth: 15, libraryGeneration: 9, now: now, calendar: calendar
        )
    }

    @Test func theSameLibraryIsNotLitTwice() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        try catalog.apply(upserts: (0..<12).map { Self.song($0) })
        #expect(try Self.load(catalog) == nil, "nothing saved yet")
        let lit = try Self.light(catalog)
        #expect(lit.availability.songCounts.values.contains(12), "fixture")
        lit.save(in: catalog)

        let restored = try #require(try Self.load(catalog, history: 54))
        #expect(restored.availability.libraryGeneration == 9, "the generation of this launch")
        #expect(restored.availability.songCounts == lit.availability.songCounts)
        #expect(restored.availability.scores == lit.availability.scores)
        #expect(restored.availability.coverSongIDs == lit.availability.coverSongIDs)
        #expect(restored.availability.computedAt == lit.availability.computedAt)
        #expect(restored.personal == lit.personal)
        #expect(restored.profileFingerprint == lit.profileFingerprint)
        #expect(restored.historyCount == 40)
    }

    @Test func anythingTheLightingReadsAsksForANewOne() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        try catalog.apply(upserts: (0..<12).map { Self.song($0) })
        let lit = try Self.light(catalog)
        lit.save(in: catalog)
        #expect(try Self.load(catalog, history: 55) == nil, "listened to more")
        #expect(try Self.load(catalog, history: 39) == nil, "the history was cleared")
        #expect(try Self.load(catalog, now: Self.now.addingTimeInterval(86_400)) == nil, "another day")
        #expect(try Self.load(catalog, intents: [.builtIn(.jazz)]) == nil, "other intents")
        #expect(try Self.load(catalog, curated: [.builtIn(.focus)]) == nil, "newly curated")
        #expect(try Self.load(catalog) != nil)

        try catalog.apply(upserts: [Self.song(3, genre: "Rock")])
        #expect(try Self.load(catalog) == nil, "a tag was edited")
        lit.save(in: catalog)
        #expect(try Self.load(catalog) == nil, "a lighting of the previous library is not recorded for this one")
        try Self.light(catalog).save(in: catalog)
        #expect(try Self.load(catalog) != nil)
        try catalog.setSourceEnabled(false, sourceID: "shelf")
        #expect(try Self.load(catalog) == nil, "a source was turned off")
    }
}
