import Foundation
import Testing
@testable import PrimuseKit

@Test func songInfoKeepsAlbumCreditsSeparateFromPerformers() {
    var song = Song(id: "one", title: "独舞", artistName: "林俊杰", albumArtistName: "  JJ Lin  ",
                    fileFormat: .flac, filePath: "/one.flac", sourceID: "local")
    #expect(song.displayArtistName() == "林俊杰")
    #expect(song.displayAlbumArtistName() == "JJ Lin")
    song.albumArtistName = "林俊杰"
    #expect(song.displayAlbumArtistName() == "林俊杰")
    song.albumArtistName = " \n "
    #expect(song.displayAlbumArtistName() == nil)
    song.sourceAlbumArtistNames = ["North / West", "JJ Lin", "jj lin"]
    var configuration = ArtistNameConfiguration.defaultValue
    configuration.displaySeparator = " + "
    #expect(song.displayAlbumArtistName(configuration: configuration) == "North / West + JJ Lin")
    #expect(song.displayArtistName(configuration: configuration) == "林俊杰")
}

@Test func splitsDefaultSemicolonArtistText() {
    let names = ArtistNameParser.names(rawName: "陈试声; 林测")

    #expect(names == ["陈试声", "林测"])
    #expect(ArtistNameParser.displayName(rawName: "陈试声; 林测") == "陈试声 / 林测")
}

@Test func acceptsFullWidthDefaultSeparatorAndDeduplicatesNames() {
    let names = ArtistNameParser.names(rawName: "A； B; a")

    #expect(names == ["A", "B"])
}

@Test func splitsDefaultSlashAndIdeographicCommaArtistText() {
    #expect(ArtistNameParser.names(rawName: "陈试声/林试杰") == ["陈试声", "林试杰"])
    #expect(ArtistNameParser.names(rawName: "陈试声、林试杰") == ["陈试声", "林试杰"])
}

@Test func defaultProtectedNameKeepsSlashedBandTogether() {
    #expect(ArtistNameParser.names(rawName: "AC/DC") == ["AC/DC"])
    #expect(ArtistNameParser.names(rawName: "AC/DC/陈试声") == ["AC/DC", "陈试声"])
}

@Test func configuredSeparatorsMatchWidthVariants() {
    let configuration = ArtistNameConfiguration(
        separators: [";", "；", "/", ",", "&"],
        protectedNames: [],
        displaySeparator: " / "
    )
    #expect(ArtistNameParser.names(rawName: "蒋试光，罗样佑", configuration: configuration)
        == ["蒋试光", "罗样佑"])
    #expect(ArtistNameParser.names(rawName: "Artist＆Guest", configuration: configuration)
        == ["Artist", "Guest"])
    #expect(ArtistNameParser.names(rawName: "Ａ／Ｂ", configuration: configuration) == ["Ａ", "Ｂ"])
    #expect(ArtistNameParser.displayName(rawName: "Artist＆Guest，Third", configuration: configuration)
        == "Artist / Guest / Third")
}

@Test func fullWidthConfiguredSeparatorsAlsoMatchHalfWidthText() {
    let configuration = ArtistNameConfiguration(
        separators: ["＆", "，"], protectedNames: [], displaySeparator: " / "
    )
    #expect(ArtistNameParser.names(rawName: "Artist&Guest,Third", configuration: configuration)
        == ["Artist", "Guest", "Third"])
}

@Test func separatorWidthVariantsUseTheSameMatchingRules() {
    for (halfWidth, fullWidth) in [(";", "；"), ("/", "／"), (",", "，"), ("&", "＆"), ("､", "、")] {
        for (rule, input) in [(halfWidth, fullWidth), (fullWidth, halfWidth)] {
            let configuration = ArtistNameConfiguration(
                separators: [rule], protectedNames: [], displaySeparator: " / "
            )
            #expect(ArtistNameParser.names(rawName: "One\(input)Two", configuration: configuration)
                == ["One", "Two"])
        }
    }
}

@Test func widthMatchingHonorsProtectedNamesAndUnconfiguredSymbols() {
    let configuration = ArtistNameConfiguration(
        separators: ["&", ","], protectedNames: ["点个灯，划一船"], displaySeparator: " / "
    )
    #expect(ArtistNameParser.names(rawName: "点个灯,划一船＆Guest", configuration: configuration)
        == ["点个灯,划一船", "Guest"])
    #expect(ArtistNameParser.names(rawName: "Artist、Guest", configuration: configuration)
        == ["Artist、Guest"])
    #expect(ArtistNameParser.names(rawName: "Artist/Guest", configuration: configuration)
        == ["Artist/Guest"])
}

@Test func separatorWidthMatchingInvalidatesPreviouslyDerivedIndexes() {
    let configuration = ArtistNameConfiguration(
        separators: ["&", ","], protectedNames: [], displaySeparator: " / "
    )
    let previousSignature = "1:1|3: / |1:&|1:,|1:\u{1F}"
    #expect(configuration.cacheSignature != previousSignature)
}

@Test func preservesAuthoritativeNativeArtistBoundaries() {
    let configuration = ArtistNameConfiguration(
        separators: ["/", "&", ";"],
        protectedNames: [],
        displaySeparator: " + "
    )

    let names = ArtistNameParser.names(
        rawName: "XY/ZW & Nora & The Samples",
        sourceNames: ["XY/ZW", "Nora & The Samples"],
        configuration: configuration
    )

    #expect(names == ["XY/ZW", "Nora & The Samples"])
    #expect(ArtistNameParser.displayName(
        rawName: nil,
        sourceNames: ["XY/ZW", "Nora & The Samples"],
        configuration: configuration
    ) == "XY/ZW + Nora & The Samples")
}

@Test func protectedNameWinsBeforeConfiguredSeparator() {
    let configuration = ArtistNameConfiguration(
        separators: ["/", ";"],
        protectedNames: ["XY/ZW"],
        displaySeparator: " / "
    )

    #expect(ArtistNameParser.names(
        rawName: "XY/ZW; Guest",
        configuration: configuration
    ) == ["XY/ZW", "Guest"])
}

@Test func matchesLongestRuleFirstAndIgnoresEmptyFragments() {
    let configuration = ArtistNameConfiguration(
        separators: ["feat.", "feat", ";"],
        protectedNames: [],
        displaySeparator: " · "
    )

    #expect(ArtistNameParser.names(
        rawName: "Artist feat. Guest;; Third",
        configuration: configuration
    ) == ["Artist", "Guest", "Third"])
}

@Test func emptySeparatorListDisablesTextSplitting() {
    let configuration = ArtistNameConfiguration(
        separators: [],
        protectedNames: [],
        displaySeparator: " / "
    )

    #expect(ArtistNameParser.names(
        rawName: "One; Two",
        configuration: configuration
    ) == ["One; Two"])
}

@Test func artistConfigurationNormalizesAndRoundTrips() throws {
    let value = ArtistNameConfiguration(
        separators: [" ; ", ";", "；", ""],
        protectedNames: [" XY/ZW ", "xy/zw", ""],
        displaySeparator: " · "
    ).normalized()

    #expect(value.separators == [";", "；"])
    #expect(value.protectedNames == ["XY/ZW"])
    #expect(value.displaySeparator == " · ")

    let data = try JSONEncoder().encode(value)
    #expect(try JSONDecoder().decode(ArtistNameConfiguration.self, from: data) == value)
    #expect(value.cacheSignature == value.cacheSignature)
}

@Test func futureArtistConfigurationIsRecognizedAsUnsupported() {
    let value = ArtistNameConfiguration(
        schemaVersion: ArtistNameConfiguration.currentSchemaVersion + 1,
        separators: [";"],
        protectedNames: [],
        displaySeparator: " / "
    )

    #expect(!value.isSupported)
}

@Test func collaborationAlbumSettingDefaultsOnAndCanBeDisabledAndPersisted() throws {
    let data = Data(#"{"schemaVersion":1,"separators":["|"],"protectedNames":["XY/ZW"],"displaySeparator":" + "}"#.utf8)
    var value = try JSONDecoder().decode(ArtistNameConfiguration.self, from: data)
    #expect(value.mergesCollaborativeAlbums)
    #expect(value.separators == ["|"])
    let originalSignature = value.cacheSignature
    value.mergesCollaborativeAlbums = false
    let restored = try JSONDecoder().decode(ArtistNameConfiguration.self, from: value.encodedData())
    #expect(!restored.mergesCollaborativeAlbums)
    #expect(restored.cacheSignature != originalSignature)
    #expect(restored.protectedNames == ["XY/ZW"])
    value.mergesCollaborativeAlbums = true
    #expect(value.cacheSignature == originalSignature)
}

@Test func sameNamedAlbumSettingDefaultsOffAndInvalidatesCachedGrouping() throws {
    let data = Data(#"{"schemaVersion":1,"separators":["|"],"protectedNames":["XY/ZW"],"displaySeparator":" + ","mergesCollaborativeAlbums":true}"#.utf8)
    var value = try JSONDecoder().decode(ArtistNameConfiguration.self, from: data)
    #expect(!value.mergesSameNamedAlbums)
    let originalSignature = value.cacheSignature
    value.mergesSameNamedAlbums = true
    let restored = try JSONDecoder().decode(ArtistNameConfiguration.self, from: value.encodedData())
    #expect(restored.mergesSameNamedAlbums)
    #expect(restored.mergesCollaborativeAlbums)
    #expect(restored.separators == ["|"])
    #expect(restored.cacheSignature != originalSignature)
    value.mergesSameNamedAlbums = false
    #expect(value.cacheSignature == originalSignature)
}

@Test func songSnapshotsFromOlderVersionsDecodeWithoutNativeArtists() throws {
    let original = Song(
        id: "legacy",
        title: "Legacy",
        artistName: "Artist A; Artist B",
        fileFormat: .mp3,
        filePath: "/legacy.mp3",
        sourceID: "source"
    )
    let encoded = try JSONEncoder().encode(original)
    var object = try #require(
        JSONSerialization.jsonObject(with: encoded) as? [String: Any]
    )
    object.removeValue(forKey: "sourceArtistNames")
    let legacyData = try JSONSerialization.data(withJSONObject: object)

    let decoded = try JSONDecoder().decode(Song.self, from: legacyData)
    #expect(decoded.sourceArtistNames == nil)
    #expect(decoded.effectiveArtistNames() == ["Artist A", "Artist B"])
}
