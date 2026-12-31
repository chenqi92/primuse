import Foundation
import Testing
@testable import PrimuseKit

@Suite("Extended audio tags parsing (Comment / Mood / Language / Composer / BPM)")
struct ExtendedAudioTagsParserTests {
    @Test("ID3v2.4 parses COMM, TMOO, TLAN, TCOM, TBPM and ignores iTunNORM / SoundCheck hex")
    func parsesID3v24AndFiltersAppleControlComments() {
        let frames = [
            id3COMM(version: 4, language: "eng", description: "iTunNORM", text: " 000003E8 000003E8 00000FA0 00000FA0 000249F0 000249F0 00007FFF 00007FFF 00000000 00000000"),
            id3COMM(version: 4, language: "eng", description: "iTunSMPB", text: " 00000000 00000210 00000870 0000000000456000"),
            id3COMM(version: 4, language: "eng", description: "iTunPGAP", text: "0"),
            id3COMM(version: 4, language: "jpn", description: "Editorial", text: "Fallback note"),
            id3COMM(version: 4, language: "jpn", description: "", text: "Recorded live in Tokyo"),
            id3Text(version: 4, id: "TMOO", text: "Dreamy"),
            id3Text(version: 4, id: "TLAN", text: "Japanese"),
            id3Text(version: 4, id: "TCOM", text: "試野龍一"),
            id3Text(version: 4, id: "TBPM", text: "132"),
        ]
        let mp3 = makeID3Tag(version: 4, frames: frames) + Data([0xFF, 0xFB, 0x90, 0x64])
        let parsed = EmbeddedTagMetadataParser.parse(head: mp3, fileExtension: "mp3")

        #expect(parsed?.comment == "Recorded live in Tokyo")
        #expect(parsed?.mood == "Dreamy")
        #expect(parsed?.language == "Japanese")
        #expect(parsed?.composer == "試野龍一")
        #expect(parsed?.bpm == 132)
    }

    @Test("ID3v2 only-iTunNORM file yields nil user comment")
    func ignoresStandaloneITunNormAndSoundCheckHex() {
        let frames = [
            id3COMM(version: 3, language: "eng", description: "iTunNORM", text: " 00000512 00000512 00001234 00001234 00010000 00010000 00007FFF 00007FFF 00000100 00000100"),
            id3COMM(version: 3, language: "eng", description: "", text: "00000512 00000512 00001234 00001234 00010000 00010000 00007FFF 00007FFF 00000100"),
            id3Text(version: 3, id: "TCOM", text: "試浦由記"),
        ]
        let mp3 = makeID3Tag(version: 3, frames: frames)
        let parsed = EmbeddedTagMetadataParser.parse(head: mp3, fileExtension: "mp3")

        #expect(parsed?.comment == nil)
        #expect(parsed?.composer == "試浦由記")
    }

    @Test("ID3v2.3 UTF-16 BOM COMM, TXXX Mood/Language fallbacks, WAV id3 chunk and DSF metadata")
    func parsesID3v23UTF16AndContainerChunks() {
        let id3 = makeID3Tag(version: 3, frames: [
            id3COMM(version: 3, language: "zho", description: "", text: "模拟母带重制"),
            id3TXXX(version: 3, description: "Mood", text: "Nostalgic"),
            id3TXXX(version: 3, description: "LANGUAGE", text: "Mandarin"),
            id3Text(version: 3, id: "TCOM", text: "陈试声"),
            id3Text(version: 3, id: "TBPM", text: "96.4"),
        ])

        var wavPayload = Data("WAVE".utf8)
        var fmtLen = UInt32(16).littleEndian
        wavPayload += Data("fmt ".utf8) + withUnsafeBytes(of: &fmtLen) { Data($0) } + Data(count: 16)
        var id3Len = UInt32(id3.count).littleEndian
        wavPayload += Data("id3 ".utf8) + withUnsafeBytes(of: &id3Len) { Data($0) } + id3
        if id3.count % 2 == 1 { wavPayload.append(0) }
        var riffLen = UInt32(wavPayload.count).littleEndian
        let wav = Data("RIFF".utf8) + withUnsafeBytes(of: &riffLen) { Data($0) } + wavPayload

        let wavParsed = EmbeddedTagMetadataParser.parse(head: wav, fileExtension: "wav")
        #expect(wavParsed?.comment == "模拟母带重制")
        #expect(wavParsed?.mood == "Nostalgic")
        #expect(wavParsed?.language == "Mandarin")
        #expect(wavParsed?.composer == "陈试声")
        #expect(wavParsed?.bpm == 96)

        var dsf = Data("DSD ".utf8)
        func u64(_ v: UInt64) -> Data { var le = v.littleEndian; return withUnsafeBytes(of: &le) { Data($0) } }
        let metaOffset = UInt64(92)
        dsf += u64(28) + u64(metaOffset + UInt64(id3.count)) + u64(metaOffset)
        dsf += Data(count: Int(metaOffset) - dsf.count) + id3
        let dsfParsed = EmbeddedTagMetadataParser.parse(head: dsf, fileExtension: "dsf")
        #expect(dsfParsed?.comment == "模拟母带重制")
        #expect(dsfParsed?.mood == "Nostalgic")
        #expect(dsfParsed?.composer == "陈试声")
        #expect(dsfParsed?.bpm == 96)
    }

    @Test("FLAC mood aliases keep distinct values without using style or genre as mood")
    func flacMoodAliases() {
        let payload = vorbisCommentPayload([
            "mood= Quiet ", "MOODS=Quiet", "Moods=Blue", "MOOD= ", "WM/Mood=Warm", "GENRE=Jazz"
        ])
        let tags = EmbeddedTagMetadataParser.parse(head: makeFLAC(vorbisPayload: payload), fileExtension: "FLAC")
        #expect(tags?.mood == "Quiet; Blue; Warm")
        let untagged = makeFLAC(vorbisPayload: vorbisCommentPayload(["STYLE=Chill", "GENRE=Rock", "MOOD=  "]))
        #expect(EmbeddedTagMetadataParser.parse(head: untagged, fileExtension: "flac")?.mood == nil)
    }

    @Test("BPM text beyond the integer range means no BPM instead of a trap", arguments: [
        "1e30", "1234567890123456789012345", "18446744073709551615", "9223372036854775808", "inf", "nan", "-120", "0",
    ])
    func ignoresOutOfRangeBPM(text: String) {
        #expect(EmbeddedTagMetadataParser.metadata(fromTagValues: ["BPM": [text]]).bpm == nil)
        let id3 = EmbeddedTagMetadataParser.parse(
            head: makeID3Tag(version: 4, frames: [id3Text(version: 4, id: "TBPM", text: text)]), fileExtension: "mp3")
        #expect(id3?.bpm == nil)
    }

    @Test("Vorbis comments in FLAC and Opus resolve case-insensitive Comment/Description, Mood, Language, Composer, BPM/Tempo")
    func parsesVorbisCommentsCaseInsensitively() {
        let flacBlock = vorbisCommentPayload([
            "description=Fallback description",
            "Comment=24-bit vinyl transfer",
            "mood=Chill",
            "Mood=Late Night",
            "LaNgUaGe=English",
            "composer=Kieran Vale",
            "TEMPO=90",
        ])
        let flac = makeFLAC(vorbisPayload: flacBlock)
        let flacParsed = EmbeddedTagMetadataParser.parse(head: flac, fileExtension: "flac")
        #expect(flacParsed?.comment == "24-bit vinyl transfer")
        #expect(flacParsed?.mood == "Chill; Late Night")
        #expect(flacParsed?.language == "English")
        #expect(flacParsed?.composer == "Kieran Vale")
        #expect(flacParsed?.bpm == 90)

        let opusVorbis = vorbisCommentPayload([
            "DESCRIPTION=Opus liner notes",
            "BPM=174 BPM",
            "COMPOSER=Mira Sol",
            "lyricist=Lin Qing",
            "LYRICIST=  ",
            "Lyricist=lin qing",
            "LYRICIST=Chen Mo",
        ])
        let opus = makeSingleSegmentOggPage(Data("OpusTags".utf8) + opusVorbis)
        let opusParsed = EmbeddedTagMetadataParser.parse(head: opus, fileExtension: "opus")
        #expect(opusParsed?.comment == "Opus liner notes")
        #expect(opusParsed?.composer == "Mira Sol")
        #expect(opusParsed?.lyricist == "Lin Qing; Chen Mo")
        #expect(opusParsed?.bpm == 174)
    }

    @Test("FLAC LYRICIST and MP3 ID3 TEXT parse multi-person lyricists separately from lyrics while keeping composer")
    func parsesFlacLyricistAndID3TextFrames() {
        let flacBlock = vorbisCommentPayload([
            "COMPOSER=Artist 3",
            "composer=Artist 4",
            "LYRICIST= Artist 5 ",
            "lyricist=artist 5",
            "LYRICIST=Artist 6",
            "LYRICIST=   ",
            "LYRICS=Verse one line",
        ])
        let flacParsed = EmbeddedTagMetadataParser.parse(head: makeFLAC(vorbisPayload: flacBlock), fileExtension: "flac")
        #expect(flacParsed?.composer == "Artist 3; Artist 4")
        #expect(flacParsed?.lyricist == "Artist 5; Artist 6")
        #expect(flacParsed?.lyrics == "Verse one line")

        let id3v24 = makeID3Tag(version: 4, frames: [
            id3Text(version: 4, id: "TCOM", text: "Artist 3\0Artist 4\0artist 3"),
            id3Text(version: 4, id: "TEXT", text: "Artist 5\0 \0Artist 6\0ARTIST 5"),
            id3USLT(version: 4, language: "eng", description: "", text: "Sung lyric line"),
        ])
        let mp3v24 = EmbeddedTagMetadataParser.parse(head: id3v24 + Data([0xFF, 0xFB, 0x90, 0x64]), fileExtension: "mp3")
        #expect(mp3v24?.composer == "Artist 3; Artist 4")
        #expect(mp3v24?.lyricist == "Artist 5; Artist 6")
        #expect(mp3v24?.lyrics == "Sung lyric line")

        let lyricsOnlyID3 = makeID3Tag(version: 4, frames: [
            id3USLT(version: 4, language: "eng", description: "", text: "Only lyrics here"),
        ])
        let lyricsOnlyParsed = EmbeddedTagMetadataParser.parse(head: lyricsOnlyID3, fileExtension: "mp3")
        #expect(lyricsOnlyParsed?.lyrics == "Only lyrics here")
        #expect(lyricsOnlyParsed?.lyricist == nil)

        let id3v23 = makeID3Tag(version: 3, frames: [
            id3Text(version: 3, id: "TCOM", text: "Sun/Moon"),
            id3Text(version: 3, id: "TEXT", text: "Vale, Kieran"),
        ])
        let mp3v23 = EmbeddedTagMetadataParser.parse(head: id3v23, fileExtension: "mp3")
        #expect(mp3v23?.composer == "Sun/Moon")
        #expect(mp3v23?.lyricist == "Vale, Kieran")

        let id3TxxxFallback = makeID3Tag(version: 4, frames: [
            id3TXXX(version: 4, description: "LYRICIST", text: "Artist 7"),
        ])
        #expect(EmbeddedTagMetadataParser.parse(head: id3TxxxFallback, fileExtension: "mp3")?.lyricist == "Artist 7")
    }

    @Test("MP4 ilst parses ©cmt, ©wrt, 16-bit tmpo and case-insensitive freeform MOOD / LANGUAGE in head and tail")
    func parsesMP4IlstAtomsInHeadAndTail() {
        let ilst = mp4Box("ilst",
            mp4TextItem("\u{00A9}cmt", "Studio master note")
            + mp4TextItem("\u{00A9}wrt", "試田よう子")
            + mp4TempoItem(142)
            + mp4FreeformItem(mean: "com.apple.iTunes", name: "iTunNORM", value: " 000003E8 000003E8")
            + mp4FreeformItem(mean: "com.apple.itunes", name: "mood", value: "Energetic")
            + mp4FreeformItem(mean: "com.apple.iTunes", name: "Language", value: "Japanese")
        )
        let moov = mp4Box("moov", mp4Box("udta", mp4Box("meta", Data(count: 4) + ilst)))
        let ftyp = mp4Box("ftyp", Data("M4A \0\0\0\0M4A mp42".utf8))
        let mdat = mp4Box("mdat", Data(repeating: 0x11, count: 64))

        let headFirst = EmbeddedTagMetadataParser.parse(head: ftyp + moov + mdat, fileExtension: "m4a")
        #expect(headFirst?.comment == "Studio master note")
        #expect(headFirst?.composer == "試田よう子")
        #expect(headFirst?.bpm == 142)
        #expect(headFirst?.mood == "Energetic")
        #expect(headFirst?.language == "Japanese")

        let tailMoov = EmbeddedTagMetadataParser.parse(head: ftyp + mdat, tail: Data(count: 32) + moov, fileExtension: "m4a")
        #expect(tailMoov?.comment == "Studio master note")
        #expect(tailMoov?.composer == "試田よう子")
        #expect(tailMoov?.bpm == 142)
        #expect(tailMoov?.mood == "Energetic")
        #expect(tailMoov?.language == "Japanese")
    }

    @Test("MP4 的 ldes / desc 只当有声书简介读出来，不并进注释")
    func readsISOBookDescriptionWithoutTouchingComment() {
        func file(_ items: Data) -> Data {
            let moov = mp4Box("moov", mp4Box("udta", mp4Box("meta", Data(count: 4) + mp4Box("ilst", items))))
            return mp4Box("ftyp", Data("M4B \0\0\0\0M4B mp42".utf8)) + moov + mp4Box("mdat", Data(repeating: 0x11, count: 16))
        }
        let both = file(mp4TextItem("desc", "短简介") + mp4TextItem("ldes", "完整的长简介") + mp4TextItem("\u{00A9}cmt", "注释"))
        #expect(EmbeddedTagMetadataParser.isoBookDescription(head: both) == "完整的长简介")
        #expect(EmbeddedTagMetadataParser.parse(head: both, fileExtension: "m4b")?.comment == "注释")

        let shortOnly = file(mp4TextItem("desc", "短简介"))
        #expect(EmbeddedTagMetadataParser.isoBookDescription(head: shortOnly) == "短简介")
        #expect(EmbeddedTagMetadataParser.parse(head: shortOnly, fileExtension: "m4b")?.comment == nil)
        #expect(EmbeddedTagMetadataParser.isoBookDescription(head: Data(count: 32), tail: shortOnly) == "短简介")
        #expect(EmbeddedTagMetadataParser.isoBookDescription(head: file(mp4TextItem("\u{00A9}cmt", "注释"))) == nil)
    }

    // MARK: - Binary Fixtures

    private func makeID3Tag(version: UInt8, frames: [Data]) -> Data {
        let body = frames.reduce(Data(), +)
        let size = synchsafe(body.count)
        return Data([0x49, 0x44, 0x33, version, 0, 0]) + size + body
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

    private func id3COMM(version: UInt8, language: String, description: String, text: String) -> Data {
        let lang = Data(language.prefix(3).utf8)
        let payload: Data
        if version == 4 {
            payload = Data([0x03]) + lang + Data(description.utf8) + Data([0]) + Data(text.utf8)
        } else {
            payload = Data([0x01]) + lang + Data([0xFF, 0xFE]) + (description.data(using: .utf16LittleEndian) ?? Data())
                + Data([0, 0, 0xFF, 0xFE]) + (text.data(using: .utf16LittleEndian) ?? Data())
        }
        return id3Frame(version: version, id: "COMM", payload: payload)
    }

    private func id3USLT(version: UInt8, language: String, description: String, text: String) -> Data {
        let lang = Data(language.prefix(3).utf8)
        let payload = Data([0x03]) + lang + Data(description.utf8) + Data([0]) + Data(text.utf8)
        return id3Frame(version: version, id: "USLT", payload: payload)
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
        for e in entries {
            let b = Data(e.utf8)
            out += le32(b.count) + b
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

    private func makeSingleSegmentOggPage(_ packet: Data) -> Data {
        precondition(packet.count < 255)
        var page = Data("OggS".utf8) + Data([0, 0x02]) + Data(count: 8) + Data(count: 12)
        page += Data([1, UInt8(packet.count)]) + packet
        return page
    }

    private func mp4Box(_ type: String, _ body: Data) -> Data {
        be32(body.count + 8) + Data(type.isoLatin1Bytes) + body
    }

    private func mp4TextItem(_ key: String, _ value: String) -> Data {
        mp4Box(key, mp4Box("data", Data([0, 0, 0, 1, 0, 0, 0, 0]) + Data(value.utf8)))
    }

    private func mp4TempoItem(_ bpm: UInt16) -> Data {
        var be = bpm.bigEndian
        let bytes = withUnsafeBytes(of: &be) { Data($0) }
        return mp4Box("tmpo", mp4Box("data", Data([0, 0, 0, 21, 0, 0, 0, 0]) + bytes))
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

private extension String {
    var isoLatin1Bytes: Data { data(using: .isoLatin1) ?? Data() }
}
