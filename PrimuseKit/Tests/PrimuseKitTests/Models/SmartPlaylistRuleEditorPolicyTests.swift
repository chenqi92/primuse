import Foundation
import Testing
@testable import PrimuseKit

@Suite("Smart playlist rule editor policy")
struct SmartPlaylistRuleEditorPolicyTests {
    private static func makeSong(
        id: String = "song-1",
        title: String = "Track",
        year: Int? = 2015,
        duration: Double = 210,
        fileFormat: AudioFormat = .flac,
        audioCodec: AudioFormat? = nil,
        sourceID: String = "source-nas",
        dateAdded: Date = Date(timeIntervalSince1970: 1_750_000_000),
        genre: String? = "Jazz"
    ) -> Song {
        var song = Song(
            id: id,
            title: title,
            duration: duration,
            fileFormat: fileFormat,
            filePath: "/Music/\(id).\(fileFormat.rawValue)",
            sourceID: sourceID,
            genre: genre,
            year: year,
            dateAdded: dateAdded
        )
        song.audioCodec = audioCodec
        return song
    }

    @Test("Maps every field and operator pair to the expected editor control kind")
    func valueControlKindRouting() {
        #expect(SmartPlaylistRuleEditorPolicy.valueControlKind(for: .isInPlaylist, op: .equals) == .playlist)
        #expect(SmartPlaylistRuleEditorPolicy.valueControlKind(for: .fileFormat, op: .equals) == .fileFormat)
        #expect(SmartPlaylistRuleEditorPolicy.valueControlKind(for: .sourceID, op: .equals) == .source)
        #expect(SmartPlaylistRuleEditorPolicy.valueControlKind(for: .dateAdded, op: .greaterThan) == .date)
        #expect(SmartPlaylistRuleEditorPolicy.valueControlKind(for: .lastPlayedAt, op: .lessThan) == .date)
        #expect(SmartPlaylistRuleEditorPolicy.valueControlKind(for: .isFavorite, op: .equals) == .favorite)

        #expect(SmartPlaylistRuleEditorPolicy.valueControlKind(for: .year, op: .between) == .between)
        #expect(SmartPlaylistRuleEditorPolicy.valueControlKind(for: .year, op: .equals) == .numeric)
        #expect(SmartPlaylistRuleEditorPolicy.valueControlKind(for: .durationSec, op: .between) == .between)
        #expect(SmartPlaylistRuleEditorPolicy.valueControlKind(for: .durationSec, op: .greaterThan) == .numeric)
        #expect(SmartPlaylistRuleEditorPolicy.valueControlKind(for: .bpm, op: .between) == .between)
        #expect(SmartPlaylistRuleEditorPolicy.valueControlKind(for: .title, op: .contains) == .text)
        #expect(SmartPlaylistRuleEditorPolicy.valueControlKind(for: .directory, op: .contains) == .text)
    }

    @Test("Discrete picker fields expose equals/notEquals and default to equals")
    func supportedAndDefaultOperators() {
        for field in [SmartPlaylistField.isInPlaylist, .isFavorite, .fileFormat, .sourceID] {
            #expect(SmartPlaylistRuleEditorPolicy.supportedOperators(for: field) == [.equals, .notEquals])
            #expect(SmartPlaylistRuleEditorPolicy.defaultOperator(for: field) == .equals)
        }
        for field in [SmartPlaylistField.dateAdded, .lastPlayedAt] {
            #expect(SmartPlaylistRuleEditorPolicy.supportedOperators(for: field) == [.equals, .notEquals, .greaterThan, .lessThan])
            #expect(SmartPlaylistRuleEditorPolicy.defaultOperator(for: field) == .equals)
        }
        #expect(SmartPlaylistRuleEditorPolicy.supportedOperators(for: .year).contains(.between))
        #expect(SmartPlaylistRuleEditorPolicy.supportedOperators(for: .durationSec).contains(.between))
        #expect(SmartPlaylistRuleEditorPolicy.defaultOperator(for: .title) == .contains)
    }

    @Test("Field and operator transitions reset incompatible values while preserving compatible ones")
    func fieldAndOperatorTransitions() {
        var rule = SmartPlaylistRule(field: .title, op: .contains, value: "Miles Davis")

        SmartPlaylistRuleEditorPolicy.applyFieldSelection(.isInPlaylist, to: &rule)
        #expect(rule.op == .equals)
        #expect(rule.value.isEmpty)

        rule.value = "playlist-uuid-1"
        SmartPlaylistRuleEditorPolicy.applyFieldSelection(.fileFormat, to: &rule)
        #expect(rule.op == .equals)
        #expect(rule.value.isEmpty)

        rule.value = AudioFormat.flac.rawValue
        SmartPlaylistRuleEditorPolicy.applyFieldSelection(.sourceID, to: &rule)
        #expect(rule.op == .equals)
        #expect(rule.value.isEmpty)

        SmartPlaylistRuleEditorPolicy.applyFieldSelection(.dateAdded, to: &rule)
        #expect(rule.op == .equals)
        #expect(rule.value == "days:7")

        rule.value = "days:30"
        SmartPlaylistRuleEditorPolicy.applyFieldSelection(.lastPlayedAt, to: &rule)
        #expect(rule.value == "days:30")

        let iso = "2026-06-15T00:00:00Z"
        rule.value = iso
        SmartPlaylistRuleEditorPolicy.applyFieldSelection(.dateAdded, to: &rule)
        #expect(rule.value == iso)

        SmartPlaylistRuleEditorPolicy.applyFieldSelection(.isFavorite, to: &rule)
        #expect(rule.op == .equals)
        #expect(rule.value == "true")

        SmartPlaylistRuleEditorPolicy.applyFieldSelection(.year, to: &rule)
        #expect(rule.op == .equals)
        #expect(rule.value.isEmpty)

        rule.value = "2000"
        SmartPlaylistRuleEditorPolicy.applyOperatorSelection(.between, to: &rule)
        #expect(SmartPlaylistRuleEditorPolicy.betweenBounds(rule.value) == ("2000", ""))

        rule.value = SmartPlaylistRuleEditorPolicy.encodeBetween(lower: "2000", upper: "2020")
        #expect(rule.value == "2000|2020")
        SmartPlaylistRuleEditorPolicy.applyFieldSelection(.bpm, to: &rule)
        #expect(rule.op == .between)
        #expect(rule.value == "2000|2020")

        SmartPlaylistRuleEditorPolicy.applyOperatorSelection(.greaterThan, to: &rule)
        #expect(rule.value == "2000")

        rule.op = .between
        rule.value = "|140"
        SmartPlaylistRuleEditorPolicy.applyOperatorSelection(.lessThan, to: &rule)
        #expect(rule.value == "140")

        SmartPlaylistRuleEditorPolicy.applyFieldSelection(.title, to: &rule)
        #expect(rule.op == .contains)
        #expect(rule.value.isEmpty)
    }

    @Test("Playlist, format and source picker values encode IDs/rawValues and round-trip through SmartPlaylistCompiledFilter")
    func discretePickersRoundTripWithCompiledFilter() {
        let playlist = Playlist(id: "pl-uuid-42", name: "Late Night Jazz")
        let source = MusicSource(id: "src-uuid-99", name: "Home NAS", type: .webdav)
        #expect(SmartPlaylistRuleEditorPolicy.playlistDisplayName(for: playlist.id, playlists: [playlist], noneLabel: "None") == "Late Night Jazz")
        #expect(SmartPlaylistRuleEditorPolicy.playlistDisplayName(for: "missing", playlists: [playlist], noneLabel: "None") == "None")
        #expect(SmartPlaylistRuleEditorPolicy.sourceDisplayName(for: source.id, sources: [source], noneLabel: "Any") == "Home NAS")
        #expect(SmartPlaylistRuleEditorPolicy.sourceDisplayName(for: "", sources: [source], noneLabel: "Any") == "Any")
        #expect(SmartPlaylistRuleEditorPolicy.formatDisplayName(for: AudioFormat.alac.rawValue, noneLabel: "Any") == AudioFormat.alac.displayName)
        #expect(SmartPlaylistRuleEditorPolicy.formatDisplayName(for: "FLAC", noneLabel: "Any") == AudioFormat.flac.displayName)
        #expect(SmartPlaylistRuleEditorPolicy.formatDisplayName(for: "", noneLabel: "Any") == "Any")

        let matchingSong = Self.makeSong(id: "s-match", fileFormat: .m4a, audioCodec: .alac, sourceID: source.id)
        let otherSong = Self.makeSong(id: "s-other", fileFormat: .mp3, sourceID: "other-src")

        let smart = SmartPlaylist(
            name: "Discrete Pickers",
            rules: [
                SmartPlaylistRule(field: .isInPlaylist, op: .equals, value: playlist.id),
                SmartPlaylistRule(field: .fileFormat, op: .equals, value: AudioFormat.alac.rawValue),
                SmartPlaylistRule(field: .sourceID, op: .equals, value: source.id),
            ],
            combinator: .and
        )
        let filter = SmartPlaylistCompiledFilter.compile(
            smart,
            context: SmartPlaylistEvaluationContext(playlistMembersByID: [playlist.id: [matchingSong.id]])
        )
        #expect(filter.matches(song: matchingSong))
        #expect(!filter.matches(song: otherSong))

        let excludedPlaylist = SmartPlaylist(
            name: "Not in Playlist",
            rules: [SmartPlaylistRule(field: .isInPlaylist, op: .notEquals, value: playlist.id)]
        )
        let excludedFilter = SmartPlaylistCompiledFilter.compile(
            excludedPlaylist,
            context: SmartPlaylistEvaluationContext(playlistMembersByID: [playlist.id: [matchingSong.id]])
        )
        #expect(!excludedFilter.matches(song: matchingSong))
        #expect(excludedFilter.matches(song: otherSong))
    }

    @Test("Date values support both relative days:N and exact ISO8601 dates matching SmartPlaylistCompiledFilter")
    func dateValueEncodingAndEvaluation() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(secondsFromGMT: 8 * 3600))
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 6, day: 20, hour: 12)))
        let threeDaysAgo = try #require(calendar.date(byAdding: .day, value: -3, to: now))
        let twentyDaysAgo = try #require(calendar.date(byAdding: .day, value: -20, to: now))

        #expect(SmartPlaylistRuleEditorPolicy.encodeRecentDays(0) == "days:1")
        #expect(SmartPlaylistRuleEditorPolicy.encodeRecentDays(9999) == "days:3650")
        let recentEncoded = SmartPlaylistRuleEditorPolicy.encodeRecentDays(7)
        #expect(recentEncoded == "days:7")
        #expect(SmartPlaylistRuleEditorPolicy.parseDateValue(recentEncoded) == .recentDays(7))

        let recentSmart = SmartPlaylist(
            name: "Recent 7d",
            rules: [SmartPlaylistRule(field: .dateAdded, op: .greaterThan, value: recentEncoded)]
        )
        let recentFilter = SmartPlaylistCompiledFilter.compile(
            recentSmart,
            context: SmartPlaylistEvaluationContext(now: now, calendar: calendar)
        )
        #expect(recentSmart.usesRelativeDates)
        #expect(recentFilter.matches(song: Self.makeSong(id: "new", dateAdded: threeDaysAgo)))
        #expect(!recentFilter.matches(song: Self.makeSong(id: "old", dateAdded: twentyDaysAgo)))

        let targetDay = try #require(calendar.date(from: DateComponents(year: 2026, month: 6, day: 15, hour: 18, minute: 30)))
        let exactEncoded = SmartPlaylistRuleEditorPolicy.encodeExactDate(targetDay, calendar: calendar)
        guard case .exactDate(let parsedDate) = SmartPlaylistRuleEditorPolicy.parseDateValue(exactEncoded) else {
            Issue.record("Expected exact ISO8601 date, got \(exactEncoded)")
            return
        }
        #expect(calendar.isDate(parsedDate, inSameDayAs: targetDay))

        let onDay = try #require(calendar.date(from: DateComponents(year: 2026, month: 6, day: 15, hour: 9)))
        let previousDay = try #require(calendar.date(from: DateComponents(year: 2026, month: 6, day: 14, hour: 23)))
        let nextDay = try #require(calendar.date(from: DateComponents(year: 2026, month: 6, day: 16, hour: 1)))

        let exactSmart = SmartPlaylist(
            name: "Exact Day",
            rules: [SmartPlaylistRule(field: .lastPlayedAt, op: .equals, value: exactEncoded)]
        )
        #expect(!exactSmart.usesRelativeDates)
        let exactFilter = SmartPlaylistCompiledFilter.compile(
            exactSmart,
            context: SmartPlaylistEvaluationContext(
                lastPlayedBySongID: ["on": onDay, "prev": previousDay, "next": nextDay],
                now: now,
                calendar: calendar
            )
        )
        #expect(exactFilter.matches(song: Self.makeSong(id: "on")))
        #expect(!exactFilter.matches(song: Self.makeSong(id: "prev")))
        #expect(!exactFilter.matches(song: Self.makeSong(id: "next")))

        let beforeSmart = SmartPlaylist(
            name: "Before Exact Day",
            rules: [SmartPlaylistRule(field: .dateAdded, op: .lessThan, value: exactEncoded)]
        )
        let beforeFilter = SmartPlaylistCompiledFilter.compile(
            beforeSmart,
            context: SmartPlaylistEvaluationContext(now: now, calendar: calendar)
        )
        #expect(beforeFilter.matches(song: Self.makeSong(id: "prev", dateAdded: previousDay)))
        #expect(!beforeFilter.matches(song: Self.makeSong(id: "next", dateAdded: nextDay)))
    }

    @Test("Between input encodes min|max, strips stray delimiters, and matches integer and double fields")
    func betweenEncodingAndEvaluation() {
        #expect(SmartPlaylistRuleEditorPolicy.encodeBetween(lower: "2000", upper: "2020") == "2000|2020")
        #expect(SmartPlaylistRuleEditorPolicy.encodeBetween(lower: "20|00", upper: "20|20") == "2000|2020")
        #expect(SmartPlaylistRuleEditorPolicy.encodeBetween(lower: " ", upper: "") == "")
        #expect(SmartPlaylistRuleEditorPolicy.betweenBounds("2000|2020") == ("2000", "2020"))
        #expect(SmartPlaylistRuleEditorPolicy.betweenBounds("2000") == ("2000", ""))

        let emptyBetween = SmartPlaylistRule(field: .year, op: .between, value: SmartPlaylistRuleEditorPolicy.encodeBetween(lower: "", upper: ""))
        #expect(emptyBetween.isEffectivelyEmpty)

        let smart = SmartPlaylist(
            name: "2000s 3-5 min",
            rules: [
                SmartPlaylistRule(field: .year, op: .between, value: SmartPlaylistRuleEditorPolicy.encodeBetween(lower: "2000", upper: "2010")),
                SmartPlaylistRule(field: .durationSec, op: .between, value: SmartPlaylistRuleEditorPolicy.encodeBetween(lower: "180.5", upper: "300.5")),
            ],
            combinator: .and
        )
        let filter = SmartPlaylistCompiledFilter.compile(smart)
        #expect(filter.matches(song: Self.makeSong(id: "in", year: 2005, duration: 240)))
        #expect(!filter.matches(song: Self.makeSong(id: "old", year: 1998, duration: 240)))
        #expect(!filter.matches(song: Self.makeSong(id: "short", year: 2005, duration: 120)))
    }

    @Test("Top-level rule group creation, removal and exclusion toggle match SmartPlaylist and AmbientSoundRules semantics")
    func topLevelGroupMutationsAndExclusion() {
        var groups = [SmartPlaylistRuleEditorPolicy.defaultRuleGroup()]
        groups[0].rules = [SmartPlaylistRule(field: .genre, op: .contains, value: "jazz")]

        SmartPlaylistRuleEditorPolicy.toggleTopLevelGroupExclusion(at: 0, in: &groups)
        #expect(groups[0].isExcluded)
        #expect(!AmbientSoundRules(groups: groups).hasIncludedGroup)

        SmartPlaylistRuleEditorPolicy.appendTopLevelGroup(to: &groups)
        #expect(groups.count == 2)
        groups[1].rules = [SmartPlaylistRule(field: .fileFormat, op: .equals, value: AudioFormat.flac.rawValue)]
        #expect(!groups[1].isExcluded)
        #expect(AmbientSoundRules(groups: groups).hasIncludedGroup)

        let smart = SmartPlaylist(
            name: "FLAC except Jazz",
            ruleGroups: groups,
            groupCombinator: .and
        )
        let filter = SmartPlaylistCompiledFilter.compile(smart)
        #expect(filter.matches(song: Self.makeSong(id: "rock-flac", fileFormat: .flac, genre: "Rock")))
        #expect(!filter.matches(song: Self.makeSong(id: "jazz-flac", fileFormat: .flac, genre: "Jazz")))
        #expect(!filter.matches(song: Self.makeSong(id: "rock-mp3", fileFormat: .mp3, genre: "Rock")))

        let ambient = AmbientSoundRules(groups: groups, groupCombinator: .and)
        #expect(ambient.matches(Self.makeSong(id: "ambient-flac", fileFormat: .flac, genre: "Ambient")))
        #expect(!ambient.matches(Self.makeSong(id: "jazz-flac", fileFormat: .flac, genre: "Jazz")))

        let removedID = groups[0].id
        SmartPlaylistRuleEditorPolicy.removeTopLevelGroup(id: removedID, from: &groups)
        #expect(groups.count == 1)
        #expect(!groups[0].isExcluded)

        let lastID = groups[0].id
        SmartPlaylistRuleEditorPolicy.removeTopLevelGroup(id: lastID, from: &groups)
        #expect(groups.count == 1)
        #expect(groups[0].id != lastID)
    }
}
