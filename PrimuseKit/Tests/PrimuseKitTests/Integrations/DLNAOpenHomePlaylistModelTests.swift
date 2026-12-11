import Foundation
import Testing
@testable import PrimuseKit

@Suite("OpenHome Playlist 队列状态机与协议序列化")
struct DLNAOpenHomePlaylistModelTests {
    private func makeMedia(_ index: Int) -> DLNARendererMediaItem {
        let uri = "http://192.168.1.10:8200/MediaItems/\(index).flac"
        return DLNARendererMediaItem(
            uri: uri,
            url: URL(string: uri)!,
            metadata: "",
            title: "Track \(index)",
            artist: "Artist \(index)",
            album: "Album",
            duration: 200,
            fileFormat: .flac,
            audioCodec: .flac,
            sampleRate: 96_000,
            bitDepth: 24
        )
    }

    @Test("Insert 维护顺序、Token 递增与大端序 UInt32 IdArray Base64 编码")
    func insertOrderingAndBigEndianIdArray() throws {
        var playlist = DLNAOpenHomePlaylistModel()
        #expect(playlist.idArrayBase64.isEmpty)

        let id1 = try playlist.insert(afterID: 0, media: makeMedia(1))
        let id2 = try playlist.insert(afterID: id1, media: makeMedia(2))
        let id3 = try playlist.insert(afterID: 0, media: makeMedia(0))
        #expect(id1 == 1)
        #expect(id2 == 2)
        #expect(id3 == 3)
        #expect(playlist.entries.map(\.id) == [3, 1, 2])
        #expect(playlist.currentTrackID == 1)
        #expect(throws: DLNAOpenHomePlaylistModel.InsertError.afterIdNotFound) {
            try playlist.insert(afterID: 999, media: makeMedia(4))
        }

        let decoded = try #require(Data(base64Encoded: playlist.idArrayBase64))
        #expect(Array(decoded) == [
            0, 0, 0, 3,
            0, 0, 0, 1,
            0, 0, 0, 2,
        ])
        #expect(DLNAOpenHomePlaylistModel.decodeIdArrayBase64(playlist.idArrayBase64) == [3, 1, 2])
    }

    @Test("ReadList XML 构建、删除当前曲目自动衔接、顺序推进与循环控制")
    func readListDeletionAndTraversal() throws {
        var playlist = DLNAOpenHomePlaylistModel()
        _ = try playlist.insert(afterID: 0, media: makeMedia(1))
        _ = try playlist.insert(afterID: 1, media: makeMedia(2))
        _ = try playlist.insert(afterID: 2, media: makeMedia(3))

        let xml = DLNAOpenHomeProtocol.buildTrackListXML(idListRaw: "1 3 999", playlist: playlist)
        #expect(xml.contains("<Id>1</Id>"))
        #expect(xml.contains("<Id>3</Id>"))
        #expect(!xml.contains("<Id>2</Id>"))

        let selected1 = playlist.selectTrack(id: 1)
        #expect(selected1?.id == 1)
        #expect(playlist.peekSequentialNext?.id == 2)
        let adv2 = playlist.advanceToNext()
        #expect(adv2?.id == 2)
        let adv3 = playlist.advanceToNext()
        #expect(adv3?.id == 3)
        let advEnd = playlist.advanceToNext()
        #expect(advEnd == nil)

        playlist.isRepeatEnabled = true
        #expect(playlist.peekSequentialNext?.id == 1)
        let advWrap = playlist.advanceToNext()
        #expect(advWrap?.id == 1)

        // Delete active track 1 -> moves selection to track 2
        let didDelete = playlist.delete(id: 1)
        #expect(didDelete)
        #expect(playlist.currentTrackID == 2)

        playlist.deleteAll()
        #expect(playlist.entries.isEmpty)
        #expect(playlist.currentTrackID == 0)
    }

    @Test("底层无缝切歌后 syncCurrentTrackIfAdvanced 同步当前曲目与计数器")
    func gaplessAdvanceSyncsCurrentTrackAndCounters() throws {
        var playlist = DLNAOpenHomePlaylistModel()
        let first = makeMedia(10)
        let second = makeMedia(11)
        _ = try playlist.insert(afterID: 0, media: first)
        _ = try playlist.insert(afterID: 1, media: second)
        _ = playlist.selectTrack(id: 1)
        let countBefore = playlist.trackCount

        let didAdvanceSame = playlist.syncCurrentTrackIfAdvanced(toURI: first.uri)
        #expect(!didAdvanceSame)
        let didAdvanceNext = playlist.syncCurrentTrackIfAdvanced(toURI: second.uri)
        #expect(didAdvanceNext)
        #expect(playlist.currentTrackID == 2)
        #expect(playlist.trackCount == countBefore + 1)
    }

    @Test("UPnP 状态到 OpenHome Playlist 状态映射")
    func transportStateMapping() {
        #expect(DLNAOpenHomeProtocol.playlistTransportState(fromUPnPState: "PLAYING") == "Playing")
        #expect(DLNAOpenHomeProtocol.playlistTransportState(fromUPnPState: "PAUSED_PLAYBACK") == "Paused")
        #expect(DLNAOpenHomeProtocol.playlistTransportState(fromUPnPState: "TRANSITIONING") == "Buffering")
        #expect(DLNAOpenHomeProtocol.playlistTransportState(fromUPnPState: "STOPPED") == "Stopped")
    }
}
