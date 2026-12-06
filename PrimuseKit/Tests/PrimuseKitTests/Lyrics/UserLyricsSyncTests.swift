import Foundation
import Testing
@testable import PrimuseKit

@Suite("User lyrics iCloud sync policy")
struct UserLyricsSyncTests {
    private func sampleAppleMusicSong(
        rawID: String,
        title: String = "海风列车",
        artist: String = "林岸",
        album: String? = "潮汐集",
        duration: TimeInterval = 214.2
    ) -> Song {
        Song(
            id: "am-\(rawID)",
            title: title,
            albumTitle: album,
            artistName: artist,
            albumArtistName: artist,
            trackNumber: 1,
            duration: duration,
            fileFormat: .aac,
            filePath: rawID,
            sourceID: AppleMusicLibraryIdentity.sourceID
        )
    }

    @Test("Compressed lyrics document round-trips word-level lines and translations")
    func documentRoundTrip() throws {
        let lines = [
            LyricLine(
                timestamp: 12.4,
                text: "穿过晨雾驶向远岸",
                syllables: [
                    LyricSyllable(text: "穿过", start: 12.4, end: 12.9),
                    LyricSyllable(text: "晨雾", start: 12.9, end: 13.5),
                    LyricSyllable(text: "驶向远岸", start: 13.5, end: 14.8),
                ],
                manualTranslation: LyricManualTranslation(text: "Sailing through morning mist", source: .localEditor)
            )
        ]
        let state = try #require(UserLyricsDocumentState.saved(lines: lines, updatedAt: 1_000))
        let decoded = try #require(state.decodedLines())
        #expect(decoded.count == 1)
        #expect(decoded[0].text == "穿过晨雾驶向远岸")
        #expect(decoded[0].syllables?.count == 3)
        #expect(decoded[0].manualTranslation?.text == "Sailing through morning mist")
    }

    @Test("Mac library ID and iPhone catalog or persistent ID produce the same Apple Music sync record ID")
    func appleMusicCrossDeviceMatching() {
        let macLibrarySong = sampleAppleMusicSong(rawID: "i.X9812abcd", duration: 214.2)
        let phoneCatalogSong = sampleAppleMusicSong(rawID: "1789012345", duration: 214.4)
        let phonePersistentSong = sampleAppleMusicSong(rawID: "6819203948102", album: "潮汐集 - Single", duration: 214.3)
        let liveVersion = sampleAppleMusicSong(rawID: "1789099999", duration: 289.0)

        let macSignature = UserLyricsSyncSongSignature(song: macLibrarySong)
        let catalogSignature = UserLyricsSyncSongSignature(song: phoneCatalogSong)

        #expect(UserLyricsSyncPolicy.recordID(for: macSignature) == UserLyricsSyncPolicy.recordID(for: catalogSignature))
        #expect(UserLyricsSyncPolicy.isValidRecordID(UserLyricsSyncPolicy.recordID(for: macSignature)))
        #expect(macSignature.matchesAppleMusic(phoneCatalogSong))
        #expect(macSignature.matchesAppleMusic(phonePersistentSong))
        #expect(!macSignature.matchesAppleMusic(liveVersion))
    }

    @Test("Merging preserves independent lyrics edits on Mac and timing offset edits on iPhone")
    func independentDocumentAndOffsetMerge() throws {
        let song = sampleAppleMusicSong(rawID: "i.sync01")
        let signature = UserLyricsSyncSongSignature(song: song)
        let doc = try #require(UserLyricsDocumentState.saved(
            lines: [LyricLine(timestamp: 5.0, text: "第一行灯火")],
            updatedAt: 500
        ))
        let macRecord = UserLyricsSyncRecord(signature: signature, document: doc, offset: nil)
        let phoneRecord = UserLyricsSyncRecord(
            signature: signature,
            document: nil,
            offset: UserLyricsOffsetState(delay: -0.6, updatedAt: 620)
        )

        let forward = UserLyricsSyncPolicy.merged(macRecord, phoneRecord)
        let backward = UserLyricsSyncPolicy.merged(phoneRecord, macRecord)
        #expect(forward == backward)
        #expect(forward.document?.decodedLines()?.first?.text == "第一行灯火")
        #expect(forward.offset?.delay == -0.6)
    }

    @Test("Later clear overrides older saved lyrics, and later save overrides older clear")
    func clearAndSaveOrdering() throws {
        let signature = UserLyricsSyncSongSignature(songID: "nas-song-1", sourceID: "nas")
        let earlySave = UserLyricsSyncRecord(
            signature: signature,
            document: try #require(UserLyricsDocumentState.saved(
                lines: [LyricLine(timestamp: 1.0, text: "旧歌词")],
                updatedAt: 100
            ))
        )
        let clearRecord = UserLyricsSyncRecord(
            signature: signature,
            document: .cleared(updatedAt: 200)
        )
        let afterClear = UserLyricsSyncPolicy.merged(earlySave, clearRecord)
        #expect(afterClear.document?.kind == .cleared)

        let laterSave = UserLyricsSyncRecord(
            signature: signature,
            document: try #require(UserLyricsDocumentState.saved(
                lines: [LyricLine(timestamp: 1.0, text: "重调后的新歌词")],
                updatedAt: 300
            ))
        )
        let afterResave = UserLyricsSyncPolicy.merged(afterClear, laterSave)
        #expect(afterResave.document?.decodedLines()?.first?.text == "重调后的新歌词")
    }
}
