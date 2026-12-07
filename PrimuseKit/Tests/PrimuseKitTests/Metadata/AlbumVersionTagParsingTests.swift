import Foundation
import Testing
@testable import PrimuseKit

/// 各种标签格式里的专辑版本(#35):Vorbis comment、APE、ID3 `TXXX`、MP4 `----:com.apple.iTunes:`,
/// 字段名不分大小写;Navidrome 的别名(MusicBrainz 专辑注释)也认;通用的 `VERSION` 不算。
@Suite("Album version tag parsing")
struct AlbumVersionTagParsingTests {
    @Test("Vorbis comments in FLAC and Ogg read ALBUMVERSION in any case")
    func vorbisComments() {
        let flac = makeFLAC(vorbisPayload: vorbisCommentPayload([
            "ALBUM=藕断丝连", "albumversion=  豪华版  ", "VERSION=Remastered",
        ]))
        #expect(EmbeddedTagMetadataParser.parse(head: flac, fileExtension: "flac")?.albumVersion == "豪华版")

        let ordered = EmbeddedTagMetadataParser.metadata(fromOrderedTagValues: [("AlbumVersion", "Vinyl")])
        #expect(ordered.albumVersion == "Vinyl")
    }

    @Test("APE tags read ALBUMVERSION; the MusicBrainz album comment is the fallback")
    func apeTags() {
        let ape = makeAPEv2Tag([apeTextItem("Album", "Hits"), apeTextItem("AlbumVersion", "Deluxe")])
        #expect(EmbeddedTagMetadataParser.parse(head: Data(), tail: ape, fileExtension: "ape")?.albumVersion == "Deluxe")

        let alias = makeAPEv2Tag([apeTextItem("MUSICBRAINZ_ALBUMCOMMENT", "CD edition")])
        #expect(EmbeddedTagMetadataParser.parse(head: Data(), tail: alias, fileExtension: "ape")?.albumVersion == "CD edition")
    }

    @Test("ID3 TXXX:ALBUMVERSION in v2.3 and v2.4, through both ID3 readers")
    func id3UserText() {
        for version: UInt8 in [3, 4] {
            let tag = makeID3Tag(version: version, frames: [
                id3Text(version: version, id: "TALB", text: "Hits"),
                id3TXXX(version: version, description: "AlbumVersion", text: "Deluxe Edition"),
                id3TXXX(version: version, description: "VERSION", text: "Remastered"),
            ])
            let mp3 = tag + Data([0xFF, 0xFB, 0x90, 0x64])
            #expect(ID3TextMetadataParser.parse(head: mp3, tail: nil)?.albumVersion == "Deluxe Edition", "v2.\(version)")
            #expect(EmbeddedTagMetadataParser.parse(head: mp3, fileExtension: "mp3")?.albumVersion == "Deluxe Edition",
                    "v2.\(version)")
        }
        let comment = makeID3Tag(version: 4, frames: [
            id3TXXX(version: 4, description: "MusicBrainz Album Comment", text: "Japanese edition"),
        ])
        #expect(ID3TextMetadataParser.parse(head: comment, tail: nil)?.albumVersion == "Japanese edition")
    }

    @Test("MP4 freeform ----:com.apple.iTunes:ALBUMVERSION, in the content metadata and the extended tags")
    func mp4Freeform() throws {
        let ilst = mp4Box("ilst",
            mp4TextItem("\u{00A9}alb", "Hits")
            + mp4FreeformItem(mean: "com.apple.iTunes", name: "albumversion", value: "Vinyl")
            + mp4FreeformItem(mean: "com.apple.iTunes", name: "VERSION", value: "Remastered")
        )
        let moov = mp4Box("moov", mp4Box("udta", mp4Box("meta", Data(count: 4) + ilst)))
        let ftyp = mp4Box("ftyp", Data("M4A \0\0\0\0M4A mp42".utf8))
        let file = ftyp + moov + mp4Box("mdat", Data(repeating: 0x11, count: 64))

        let content = try #require(ISOBaseMediaLyricsParser.contentMetadata(in: file))
        #expect(content.albumVersion == "Vinyl")
        #expect(content.isFileInspectionComplete)
        #expect(EmbeddedTagMetadataParser.parse(head: file, fileExtension: "m4a")?.albumVersion == "Vinyl")
    }

    @Test("Without a version tag nothing is read, and a plain VERSION tag never counts")
    func noVersion() {
        let flac = makeFLAC(vorbisPayload: vorbisCommentPayload(["ALBUM=Hits", "VERSION=Remastered", "ALBUMVERSION=   "]))
        #expect(EmbeddedTagMetadataParser.parse(head: flac, fileExtension: "flac")?.albumVersion == nil)
        let tag = makeID3Tag(version: 4, frames: [id3TXXX(version: 4, description: "VERSION", text: "Live")])
        #expect(ID3TextMetadataParser.parse(head: tag, tail: nil)?.albumVersion == nil)
    }

    @Test("Several readers fill the version once: the first one wins, release type rides along")
    func fillingContentMetadata() {
        let first = SongContentMetadata.filling(releaseType: "album", albumVersion: " Deluxe ", into: nil)
        #expect(first?.releaseType == "album")
        #expect(first?.albumVersion == "Deluxe")
        let second = SongContentMetadata.filling(releaseType: "ep", albumVersion: "Vinyl", into: first)
        #expect(second?.releaseType == "album")
        #expect(second?.albumVersion == "Deluxe")
        #expect(SongContentMetadata.filling(releaseType: nil, albumVersion: "  ", into: nil) == nil)
    }

    // MARK: - Binary fixtures

    private func makeID3Tag(version: UInt8, frames: [Data]) -> Data {
        let body = frames.reduce(Data(), +)
        return Data([0x49, 0x44, 0x33, version, 0, 0]) + synchsafe(body.count) + body
    }

    private func id3Text(version: UInt8, id: String, text: String) -> Data {
        let payload = version == 4
            ? Data([0x03]) + Data(text.utf8)
            : Data([0x01, 0xFF, 0xFE]) + (text.data(using: .utf16LittleEndian) ?? Data())
        return id3Frame(version: version, id: id, payload: payload)
    }

    private func id3TXXX(version: UInt8, description: String, text: String) -> Data {
        let payload: Data
        if version == 4 {
            payload = Data([0x03]) + Data(description.utf8) + Data([0]) + Data(text.utf8)
        } else {
            payload = Data([0x01, 0xFF, 0xFE]) + (description.data(using: .utf16LittleEndian) ?? Data())
                + Data([0, 0, 0xFF, 0xFE]) + (text.data(using: .utf16LittleEndian) ?? Data())
        }
        return id3Frame(version: version, id: "TXXX", payload: payload)
    }

    private func id3Frame(version: UInt8, id: String, payload: Data) -> Data {
        let size = version == 4 ? synchsafe(payload.count) : be32(payload.count)
        return Data(id.utf8) + size + Data([0, 0]) + payload
    }

    private func synchsafe(_ v: Int) -> Data {
        Data([UInt8((v >> 21) & 0x7F), UInt8((v >> 14) & 0x7F), UInt8((v >> 7) & 0x7F), UInt8(v & 0x7F)])
    }

    private func be32(_ v: Int) -> Data {
        var u = UInt32(v).bigEndian
        return withUnsafeBytes(of: &u) { Data($0) }
    }

    private func le32(_ v: Int) -> Data {
        var u = UInt32(v).littleEndian
        return withUnsafeBytes(of: &u) { Data($0) }
    }

    private func vorbisCommentPayload(_ entries: [String]) -> Data {
        let vendor = Data("PrimuseTest".utf8)
        var out = le32(vendor.count) + vendor + le32(entries.count)
        for entry in entries {
            let bytes = Data(entry.utf8)
            out += le32(bytes.count) + bytes
        }
        return out
    }

    private func makeFLAC(vorbisPayload: Data) -> Data {
        var out = Data("fLaC".utf8)
        out += Data([0x00, 0x00, 0x00, 0x22]) + Data(count: 34)
        let n = vorbisPayload.count
        out += Data([0x84, UInt8((n >> 16) & 0xFF), UInt8((n >> 8) & 0xFF), UInt8(n & 0xFF)]) + vorbisPayload
        return out
    }

    private func apeTextItem(_ key: String, _ value: String) -> Data {
        let bytes = Data(value.utf8)
        return le32(bytes.count) + le32(0) + Data(key.utf8) + Data([0]) + bytes
    }

    private func makeAPEv2Tag(_ items: [Data]) -> Data {
        let body = items.reduce(Data(), +)
        let footer = Data("APETAGEX".utf8) + le32(2_000) + le32(body.count + 32) + le32(items.count) + le32(0)
            + Data(repeating: 0, count: 8)
        return body + footer
    }

    private func mp4Box(_ type: String, _ body: Data) -> Data {
        be32(body.count + 8) + (type.data(using: .isoLatin1) ?? Data()) + body
    }

    private func mp4TextItem(_ key: String, _ value: String) -> Data {
        mp4Box(key, mp4Box("data", Data([0, 0, 0, 1, 0, 0, 0, 0]) + Data(value.utf8)))
    }

    private func mp4FreeformItem(mean: String, name: String, value: String) -> Data {
        let z4 = Data(count: 4)
        return mp4Box("----",
            mp4Box("mean", z4 + Data(mean.utf8))
            + mp4Box("name", z4 + Data(name.utf8))
            + mp4Box("data", Data([0, 0, 0, 1, 0, 0, 0, 0]) + Data(value.utf8))
        )
    }
}
