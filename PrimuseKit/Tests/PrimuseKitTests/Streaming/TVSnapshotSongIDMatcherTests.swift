import CryptoKit
import Foundation
import Testing
@testable import PrimuseKit

@Suite("Apple TV snapshot song ids")
struct TVSnapshotSongIDMatcherTests {
    private func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func song(_ id: String, _ sourceID: String, _ path: String, cueStart: TimeInterval? = nil) -> Song {
        Song(id: id, title: "Track", fileFormat: .flac, filePath: path, sourceID: sourceID,
             cueSheetPath: cueStart == nil ? nil : path + ".cue", cueStartTime: cueStart)
    }

    @Test(arguments: [MusicSourceType.fnMusic, .daoliyu, .songloft, .audiobookshelf, .synologyAudioStation, .tingReader])
    func serverIdentityIsShortenedTheWayTheScannerDoes(type: MusicSourceType) {
        let full = digest("server:item:1")
        #expect(TVSnapshotSongIDMatcher.shortenedID(full, sourceID: "server", filePath: "/item/1", sourceType: type)
            == TVScanPipelinePolicy.canonicalSongID(full))
    }

    @Test func pathIdentityIsShortenedOnlyWhenTheWholeDigestIsThatPath() {
        let full = digest("nas:/Music/a.flac")
        #expect(TVSnapshotSongIDMatcher.shortenedID(full, sourceID: "nas", filePath: "/Music/a.flac", sourceType: .webdav)
            == TVScanPipelinePolicy.songID(sourceID: "nas", path: "/Music/a.flac"))
        #expect(TVSnapshotSongIDMatcher.shortenedID(full, sourceID: "nas", filePath: "/Music/b.flac", sourceType: .webdav) == nil)
        #expect(TVSnapshotSongIDMatcher.shortenedID(String(repeating: "z", count: 64), sourceID: "nas",
                                                   filePath: "/Music/a.flac", sourceType: .fnMusic) == nil)
        #expect(TVSnapshotSongIDMatcher.shortenedID(String(full.prefix(32)), sourceID: "nas",
                                                   filePath: "/Music/a.flac", sourceType: .fnMusic) == nil)
    }

    @Test func ownRowsAreRecognisedByShortIdBeforeAnyFileIsCompared() {
        let full = digest("server:item:1")
        let short = String(full.prefix(32))
        var matcher = TVSnapshotSongIDMatcher(sourceTypes: ["server": .fnMusic], ownSourceIDs: ["server"])
        matcher.note(song(full, "server", "/item/1"), isOwn: { $0 == short })
        matcher.note(song("same-id", "server", "/item/2"), isOwn: { $0 == "same-id" })
        #expect(matcher.replacements == [full: short])
        #expect(!matcher.awaitsFiles)
    }

    @Test func ownRowsWithAnUnrelatedIdAreRecognisedByTheirFile() {
        var matcher = TVSnapshotSongIDMatcher(sourceTypes: ["drive": .googleDrive], ownSourceIDs: ["drive"])
        matcher.note(song("phone-path-id", "drive", "/Music/a.flac"), isOwn: { _ in false })
        matcher.note(song("phone-cue-1", "drive", "/Music/disc.flac", cueStart: 0), isOwn: { _ in false })
        matcher.note(song("phone-cue-2", "drive", "/Music/disc.flac", cueStart: 200.5), isOwn: { _ in false })
        matcher.note(song("phone-only", "drive", "/Music/new.flac"), isOwn: { _ in false })
        matcher.note(song("other-source", "phone-drive", "/Music/a.flac"), isOwn: { _ in false })
        #expect(matcher.awaitsFiles)
        matcher.match(own: song("tv-file-id", "drive", "/Music/a.flac"))
        matcher.match(own: song("tv-later-duplicate", "drive", "/Music/a.flac"))
        matcher.match(own: song("tv-cue-2", "drive", "/Music/disc.flac", cueStart: 200.5))
        matcher.match(own: song("tv-only", "drive", "/Music/tv.flac"))
        #expect(matcher.replacements == ["phone-path-id": "tv-file-id", "phone-cue-2": "tv-cue-2"])
    }

    @Test func anObjectKeyAndItsBrowsePathAreOneFile() {
        var matcher = TVSnapshotSongIDMatcher(sourceTypes: ["bucket": .s3], ownSourceIDs: ["bucket"])
        matcher.note(song("phone-key", "bucket", "Music/a.flac"), isOwn: { _ in false })
        matcher.note(song("phone-cue", "bucket", "Music/disc.flac", cueStart: 200.5), isOwn: { _ in false })
        matcher.match(own: song("tv-key", "bucket", "/Music/a.flac"))
        matcher.match(own: song("tv-cue", "bucket", "/Music/disc.flac", cueStart: 200.5))
        #expect(matcher.replacements == ["phone-key": "tv-key", "phone-cue": "tv-cue"])
    }

    @Test func tracksInsideOneDiscImageStayApart() {
        func track(_ id: String, _ path: String) -> Song {
            var track = song(id, "drive", "/Music/disc.iso", cueStart: 0)
            track.isoAudioTrack = ISOAudioTrack(path: path, format: .flac, byteCount: 10)
            return track
        }
        var matcher = TVSnapshotSongIDMatcher(sourceTypes: ["drive": .oneDrive], ownSourceIDs: ["drive"])
        matcher.note(track("phone-1", "/01.flac"), isOwn: { _ in false })
        matcher.note(track("phone-2", "/02.flac"), isOwn: { _ in false })
        matcher.match(own: track("tv-1", "/01.flac"))
        matcher.match(own: track("tv-2", "/02.flac"))
        #expect(matcher.replacements == ["phone-1": "tv-1", "phone-2": "tv-2"])
    }

    @Test func aFileMatchWinsOverTheShortenedIdOfARowThisTVDoesNotHave() {
        let full = digest("server:item:renumbered")
        var matcher = TVSnapshotSongIDMatcher(sourceTypes: ["server": .fnMusic], ownSourceIDs: ["server"])
        matcher.note(song(full, "server", "/item/7"), isOwn: { _ in false })
        #expect(matcher.replacements == [full: String(full.prefix(32))])
        matcher.match(own: song("tv-row", "server", "/item/7"))
        #expect(matcher.replacements == [full: "tv-row"])
    }
}
