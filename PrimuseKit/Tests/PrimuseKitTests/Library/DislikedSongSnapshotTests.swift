import Foundation
import Testing
@testable import PrimuseKit

@Suite("Disliked song snapshot")
struct DislikedSongSnapshotTests {
    /// 加这几个字段之前的 `PlaylistPendingEntry`:老版本 App 解码用的就是这个形状。
    private struct LegacyPendingEntry: Codable, Equatable {
        var id: String
        var title: String
        var artists: [String]
        var album: String?
        var duration: Double?
        var origin: String?
        var externalID: String?
        var serverSourceID: String?
        var createdAt: Date
        var suggestedSongID: String?
        var formerSongID: String?
    }

    /// 加 `memberSnapshots` 之前的歌单同步信封。
    private struct LegacyEnvelope: Codable {
        var schemaVersion: Int
        var playlist: Playlist
        var songIdentities: [SongIdentity]
    }

    private let date = Date(timeIntervalSince1970: 1_800_000_000)

    private func snapshot(_ title: String = "Song", markedAt: Date? = nil) -> DislikedSongSnapshot {
        DislikedSongSnapshot(
            title: title, artists: ["A", "B"], album: "Album", duration: 201.5,
            isrc: "USRC17607839", musicBrainzRecordingID: "mbid-1", appleMusicCatalogID: "1440857781",
            markedAt: markedAt ?? date
        )
    }

    @Test func roundTripsAllFields() throws {
        let original = snapshot()
        let decoded = try JSONDecoder().decode(DislikedSongSnapshot.self, from: JSONEncoder().encode(original))
        #expect(decoded == original)
    }

    @Test func decodesRecordsMissingOptionalFields() throws {
        let json = Data(#"{"title":"Only Title"}"#.utf8)
        let decoded = try JSONDecoder().decode(DislikedSongSnapshot.self, from: json)
        #expect(decoded.title == "Only Title")
        #expect(decoded.artists.isEmpty)
        #expect(decoded.album == nil && decoded.duration == nil && decoded.isrc == nil)
        #expect(decoded.markedAt == Date(timeIntervalSince1970: 0))
        // 以后再加的字段不能让今天的解码失败。
        let future = Data(#"{"title":"T","artists":["X"],"lyricist":"Y","markedAt":0}"#.utf8)
        #expect(try JSONDecoder().decode(DislikedSongSnapshot.self, from: future).artists == ["X"])
    }

    @Test func blankIdentifiersAndBadDurationsAreDropped() {
        let value = DislikedSongSnapshot(title: "T", artists: [], album: "  ", duration: .nan, isrc: "", markedAt: date)
        #expect(value.album == nil)
        #expect(value.duration == nil)
        #expect(value.isrc == nil)
    }

    @Test func pendingEntryCarriesMetadataAndFormerID() {
        let entry = snapshot().pendingEntry(formerSongID: "song-1", origin: DislikedSongSnapshotPolicy.deletedSongOrigin, createdAt: date)
        #expect(PlaylistPendingEntry.isPendingID(entry.id))
        #expect(entry.formerSongID == "song-1")
        #expect(entry.title == "Song" && entry.artists == ["A", "B"] && entry.album == "Album" && entry.duration == 201.5)
        #expect(entry.isrc == "USRC17607839")
        #expect(entry.musicBrainzRecordingID == "mbid-1")
        #expect(entry.appleMusicCatalogID == "1440857781")
        #expect(entry.origin == DislikedSongSnapshotPolicy.deletedSongOrigin)
    }

    @Test func pendingEntryWithNewFieldsStillDecodesInOldVersions() throws {
        let entry = snapshot().pendingEntry(formerSongID: "song-1", origin: "removed-source", createdAt: date)
        let legacy = try JSONDecoder().decode(LegacyPendingEntry.self, from: JSONEncoder().encode(entry))
        #expect(legacy.id == entry.id)
        #expect(legacy.title == entry.title)
        #expect(legacy.formerSongID == "song-1")

        // 老版本写的占位(没有新键)照常解码,新字段为空。
        let old = LegacyPendingEntry(
            id: PlaylistPendingEntry.makeID(), title: "Old", artists: ["X"], album: nil, duration: 180,
            origin: "removed-source", externalID: nil, serverSourceID: nil, createdAt: date,
            suggestedSongID: nil, formerSongID: "former"
        )
        let decoded = try JSONDecoder().decode(PlaylistPendingEntry.self, from: JSONEncoder().encode(old))
        #expect(decoded.title == "Old" && decoded.formerSongID == "former")
        #expect(decoded.isrc == nil && decoded.musicBrainzRecordingID == nil && decoded.appleMusicCatalogID == nil)
    }

    @Test func envelopeSnapshotsAreOptionalBothWays() throws {
        let playlist = Playlist(id: "primuse.system.disliked", name: "Disliked", createdAt: date, updatedAt: date)
        let identity = SongIdentity(songID: "song-1", title: "Song", artistName: "A", duration: 201, cloudAccountID: nil, filePath: "/a.flac")
        let envelope = PlaylistCloudSyncEnvelope(
            playlist: playlist, songIdentities: [identity], memberSnapshots: ["song-1": snapshot()]
        )
        let data = try JSONEncoder().encode(envelope)
        let legacy = try JSONDecoder().decode(LegacyEnvelope.self, from: data)
        #expect(legacy.songIdentities == [identity])
        #expect(try JSONDecoder().decode(PlaylistCloudSyncEnvelope.self, from: data) == envelope)

        let oldData = try JSONEncoder().encode(LegacyEnvelope(schemaVersion: 1, playlist: playlist, songIdentities: [identity]))
        let upgraded = try JSONDecoder().decode(PlaylistCloudSyncEnvelope.self, from: oldData)
        #expect(upgraded.memberSnapshots == nil)
        #expect(upgraded.songIdentities == [identity])
        // 普通歌单不带快照,编码里也就没有这个键。
        let plain = try JSONEncoder().encode(PlaylistCloudSyncEnvelope(playlist: playlist, songIdentities: [identity]))
        #expect(!String(decoding: plain, as: UTF8.self).contains("memberSnapshots"))
    }

    @Test func mergeKeepsTheLaterMarkAndRetainsMembersOnly() {
        let early = snapshot("Early", markedAt: date)
        let late = snapshot("Late", markedAt: date.addingTimeInterval(60))
        let merged = DislikedSongSnapshotPolicy.merging(["a": early, "b": early], ["a": late, "c": late])
        #expect(merged["a"]?.title == "Late")
        #expect(merged["b"]?.title == "Early")
        #expect(merged["c"]?.title == "Late")
        #expect(DislikedSongSnapshotPolicy.merging(["a": late], ["a": early])["a"]?.title == "Late")

        let retained = DislikedSongSnapshotPolicy.retained(merged, keeping: ["a", "c", "missing"])
        #expect(Set(retained.keys) == ["a", "c"])
    }

    @Test func capDropsTheEarliestMarks() {
        var many: [String: DislikedSongSnapshot] = [:]
        for index in 0..<(DislikedSongSnapshotPolicy.maximumEntries + 3) {
            many["s\(index)"] = snapshot("S\(index)", markedAt: date.addingTimeInterval(Double(index)))
        }
        let capped = DislikedSongSnapshotPolicy.capped(many)
        #expect(capped.count == DislikedSongSnapshotPolicy.maximumEntries)
        #expect(capped["s0"] == nil && capped["s2"] == nil)
        #expect(capped["s3"] != nil)
    }

    @Test func appleMusicCatalogIDOnlyForCatalogItems() {
        let source = AppleMusicLibraryIdentity.sourceID
        #expect(DislikedSongSnapshot.appleMusicCatalogID(sourceID: source, filePath: "1440857781") == "1440857781")
        #expect(DislikedSongSnapshot.appleMusicCatalogID(sourceID: source, filePath: "i.abcDEF") == nil)
        #expect(DislikedSongSnapshot.appleMusicCatalogID(sourceID: "nas", filePath: "1440857781") == nil)
        #expect(DislikedSongSnapshot.appleMusicCatalogID(sourceID: source, filePath: "") == nil)
    }
}
