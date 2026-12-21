import Foundation
import GRDB
import Testing
@testable import PrimuseKit

/// 「自动归为环境音」的规则在曲库目录里:改了规则就按现有的整库重建分组那条路重分(不用重新扫描、不重新入库),
/// 新入库和改了标签的歌按当时的规则归类;没有规则时分组指纹和以前逐字相同,升级不整库重建。
@Suite("Ambient rules in the catalog", .serialized)
struct LibraryCatalogAmbientRulesTests {
    static let unknownArtist = "Unknown Artist"

    static func song(_ id: String, title: String, genre: String? = nil, source: String = "nas", path: String? = nil) -> Song {
        var song = Song(
            id: id, title: title, albumTitle: "Album \(id)", artistName: "Ada", duration: 600,
            fileFormat: .flac, filePath: path ?? "/\(source)/Album \(id)/\(id).flac", sourceID: source, genre: genre,
            dateAdded: Date(timeIntervalSince1970: 1_700_000_000)
        )
        LibraryGroupingReference.fillDerivedIDs(&song, unknownArtist: unknownArtist)
        return song
    }

    static func titleRule(_ value: String) -> AmbientSoundRules {
        AmbientSoundRules(groups: [
            SmartPlaylistRuleGroup(rules: [SmartPlaylistRule(field: .title, op: .contains, value: value)]),
        ])
    }

    static func configuration(
        rules: AmbientSoundRules = .empty,
        separatesAmbient: Bool = true,
        overrides: [String: ListeningContentKind] = [:]
    ) -> LibraryGroupingConfiguration {
        LibraryGroupingConfiguration(
            unknownArtist: unknownArtist,
            classification: SpokenWordClassificationInputs(
                overrides: overrides, separatesAmbient: separatesAmbient, ambientRules: rules
            )
        )
    }

    static func ambientIDs(_ catalog: LibraryCatalog) throws -> Set<String> {
        try catalog.songIDSet(LibrarySongScope(kinds: [.ambient]))
    }

    @Test("Changing the rules reclassifies songs already in the catalog, without importing them again")
    func ruleChangesReclassify() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        try catalog.setGroupingConfiguration(Self.configuration())
        try catalog.apply(upserts: [
            Self.song("rain", title: "Heavy Rain"),
            Self.song("ocean", title: "Ocean Waves"),
            Self.song("pop", title: "Sunny Day", genre: "Pop"),
            Self.song("book", title: "Rain Chapter", path: "/nas/Books/rain.m4b"),
        ])
        let revisionBefore = try catalog.revision()
        #expect(try Self.ambientIDs(catalog).isEmpty)
        let generation = try catalog.groupingGeneration()

        try catalog.setGroupingConfiguration(Self.configuration(rules: Self.titleRule("rain")))
        #expect(try Self.ambientIDs(catalog) == ["rain", "book"])
        #expect(try catalog.contentKind(songID: "pop") == .music)
        #expect(try catalog.groupingGeneration() == generation + 1)
        #expect(try catalog.songCount(.everything) == 4)
        #expect(try catalog.revision() >= revisionBefore)

        try catalog.setGroupingConfiguration(Self.configuration(rules: Self.titleRule("ocean")))
        #expect(try Self.ambientIDs(catalog) == ["ocean"])
        #expect(try catalog.contentKind(songID: "book") == .spokenWord)

        try catalog.setGroupingConfiguration(Self.configuration())
        #expect(try Self.ambientIDs(catalog).isEmpty)
        #expect(try catalog.contentKind(songID: "rain") == .music)
    }

    @Test("Corrections still win in the catalog: a song marked music stays music when a rule matches it")
    func correctionsWinInTheCatalog() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        try catalog.setGroupingConfiguration(Self.configuration())
        try catalog.apply(upserts: [Self.song("a", title: "Rain A"), Self.song("b", title: "Rain B")])
        try catalog.setGroupingConfiguration(Self.configuration(rules: Self.titleRule("rain"), overrides: ["a": .music]))
        #expect(try Self.ambientIDs(catalog) == ["b"])
    }

    @Test("With ambient sounds not separated the rules change nothing, and editing them then does not regroup")
    func switchOffIgnoresRules() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        try catalog.setGroupingConfiguration(Self.configuration(separatesAmbient: false))
        try catalog.apply(upserts: [Self.song("rain", title: "Heavy Rain")])
        let generation = try catalog.groupingGeneration()

        let off = Self.configuration(rules: Self.titleRule("rain"), separatesAmbient: false)
        #expect(off.fingerprint == Self.configuration(separatesAmbient: false).fingerprint)
        try catalog.setGroupingConfiguration(off)
        #expect(try catalog.groupingGeneration() == generation)
        #expect(try catalog.contentKind(songID: "rain") == .music)

        try catalog.setGroupingConfiguration(Self.configuration(rules: Self.titleRule("rain")))
        #expect(try catalog.contentKind(songID: "rain") == .ambient)
    }

    @Test("Songs added or retagged later are classified by the rules in force, without a regroup")
    func incrementalWritesFollowTheRules() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        let rules = AmbientSoundRules(groups: [
            SmartPlaylistRuleGroup(rules: [SmartPlaylistRule(field: .genre, op: .contains, value: "nature")]),
        ])
        try catalog.setGroupingConfiguration(Self.configuration(rules: rules))
        try catalog.apply(upserts: [Self.song("old", title: "Old", genre: "Rock")])
        let generation = try catalog.groupingGeneration()

        try catalog.apply(upserts: [Self.song("new", title: "Forest", genre: "Nature Sounds")])
        #expect(try catalog.contentKind(songID: "new") == .ambient)
        try catalog.apply(upserts: [Self.song("old", title: "Old", genre: "Nature; Rock")])
        #expect(try catalog.contentKind(songID: "old") == .ambient)
        try catalog.apply(upserts: [Self.song("old", title: "Old", genre: "Rock")])
        #expect(try catalog.contentKind(songID: "old") == .music)
        #expect(try catalog.groupingGeneration() == generation)
    }

    @Test("Inert ambient rules preserve the grouping fingerprint, including the pre-singles version")
    func fingerprintWithoutRulesIsUnchanged() {
        // 用这次改动之前的代码(fcb594dc7)在编译机上算出来的值。
        #expect(LibraryGroupingConfiguration().legacyFingerprint(collectionOnlySongIDs: [], albumGroupingVersion: 2) == Self.goldenDefault)
        let tagged = LibraryGroupingConfiguration(
            unknownArtist: Self.unknownArtist,
            classification: SpokenWordClassificationInputs(
                overrides: ["x": .ambient, "y": .spokenWord, SpokenWordFolderTag.overrideKey(sourceID: "nas", path: "/Books"): .spokenWord],
                separatesAmbient: false
            )
        )
        #expect(tagged.legacyFingerprint(collectionOnlySongIDs: [], albumGroupingVersion: 2) == Self.goldenTagged)
        var withRules = tagged
        withRules.classification.ambientRules = Self.titleRule("rain")
        #expect(withRules.legacyFingerprint(collectionOnlySongIDs: [], albumGroupingVersion: 2) == Self.goldenTagged)
        #expect(withRules.fingerprint == tagged.fingerprint, "rules do not count while ambient sounds are not separated")
        withRules.classification.separatesAmbient = true
        var separatedWithoutRules = tagged
        separatedWithoutRules.classification.separatesAmbient = true
        #expect(withRules.fingerprint != separatedWithoutRules.fingerprint)
    }

    static let goldenDefault = "84e31c5f240b8c92a85d8e059b64b9e6c986f3ff8bfa7d7c8f51d8780650a179"
    static let goldenTagged = "f15eb994acfb16fcb66904cbb0f31793bfa4a9be0e9dd7455f562bcd8d70e02c"

    @Test("The preview counts matching songs and those a correction holds back, outside disabled sources")
    func preview() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        let base = Self.configuration(overrides: ["held": .music])
        try catalog.setGroupingConfiguration(base)
        try catalog.apply(upserts: [
            Self.song("a", title: "Rain A"),
            Self.song("b", title: "Rain B", genre: "Rock"),
            Self.song("held", title: "Rain Held"),
            Self.song("off", title: "Rain Off", source: "usb"),
            Self.song("other", title: "Sunny"),
        ])
        try catalog.setSourceEnabled(false, sourceID: "usb")
        var inputs = base.classification
        inputs.ambientRules = Self.titleRule("rain")
        let preview = try #require(try catalog.ambientRulePreview(inputs, sampleLimit: 2))
        #expect(preview.matchingCount == 3)
        #expect(preview.heldCount == 1)
        #expect(preview.ambientCount == 2)
        #expect(preview.sampleSongIDs.count == 2)

        // 能下推的条件(整数列)走 SQL,结果与逐首判断一致。
        inputs.ambientRules = AmbientSoundRules(groups: [SmartPlaylistRuleGroup(rules: [
            SmartPlaylistRule(field: .title, op: .contains, value: "rain"),
            SmartPlaylistRule(field: .fileSize, op: .greaterThan, value: "-1"),
        ])])
        #expect(try catalog.ambientRulePreview(inputs)?.matchingCount == 3)

        inputs.ambientRules = .empty
        #expect(try catalog.ambientRulePreview(inputs) == AmbientSoundRulePreview())
        inputs.ambientRules = Self.titleRule("rain")
        #expect(try catalog.ambientRulePreview(inputs, isCancelled: { true }) == nil)
    }

    @Test("The preview walks more than one batch")
    func previewAcrossBatches() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        try catalog.setGroupingConfiguration(Self.configuration())
        let count = LibraryScale.importBatchSize + 37
        try catalog.apply(upserts: (0..<count).map { Self.song("s\($0)", title: $0 % 2 == 0 ? "Rain \($0)" : "Song \($0)") })
        var inputs = Self.configuration().classification
        inputs.ambientRules = Self.titleRule("rain")
        let preview = try #require(try catalog.ambientRulePreview(inputs))
        #expect(preview.matchingCount == (count + 1) / 2)
        #expect(preview.heldCount == 0)
    }
}
