import Foundation

/// 文件末尾的旧式标签:最后 128 字节的 ID3v1,和它前面的 APEv2(MP3Gain、foobar2000 常写)。
///
/// 标签库存一次就把两处都按它读到的内容重写:旧编码的文字写成空白,只有音量增益的 APE 被塞进全部标签和封面,
/// 自定义条目的多个值合成一个。这里先记下原来的字节,存完再放回去:没要改的字段一个字节都不动,要改的换成新值,
/// 原来没有这一项的旧标签不新添。
public struct TrailingTagPreservation: Sendable {
    /// 要改的那几项的新值;`nil` 表示清空。只看 `fields` 里有的项。
    public struct Values: Sendable {
        public var text: [EmbeddedTagFields: String]
        public var cover: Data?

        public init(text: [EmbeddedTagFields: String] = [:], cover: Data? = nil) {
            self.text = text
            self.cover = cover
        }
    }

    private struct Tail {
        /// APEv2 从头(有的话)到尾标;没有时为空。
        var ape = Data()
        /// 128 字节;没有时为空。
        var id3 = Data()
        var start: UInt64
        var bytes: Data { ape + id3 }
    }

    private static let id3Length = 128
    private static let apeFrameLength = 32

    private let original: Tail

    /// 标签库写之前调用。只读末尾那一段,不碰音频。
    public init(readingFrom url: URL, format: AudioFormat) throws {
        original = try Self.tail(of: url, format: format)
    }

    /// 标签库写完、别的改写都做完之后调用。
    @discardableResult
    public func restore(at url: URL, format: AudioFormat, changing fields: EmbeddedTagFields, values: Values) throws -> Bool {
        guard !original.bytes.isEmpty else { return false }
        let saved = try Self.tail(of: url, format: format)
        // 标签库把整个旧标签去掉时(全清空),按没有内容处理。
        let ape = original.ape.isEmpty ? saved.ape : Self.apeTag(original.ape, changing: fields, values: values)
        let id3 = original.id3.isEmpty ? saved.id3 : Self.id3Tag(original.id3, written: saved.id3, changing: fields)
        let bytes = ape + id3
        guard bytes != saved.bytes else { return false }
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: saved.start)
        try handle.write(contentsOf: bytes)
        try handle.truncate(atOffset: saved.start + UInt64(bytes.count))
        try handle.synchronize()
        return true
    }

    // MARK: 读末尾

    private static func tail(of url: URL, format: AudioFormat) throws -> Tail {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        func read(_ offset: UInt64, _ count: Int) throws -> Data {
            try handle.seek(toOffset: offset)
            return Data(try handle.read(upToCount: count) ?? Data())
        }
        var tail = Tail(start: size)
        if size >= UInt64(id3Length) {
            let bytes = try read(size - UInt64(id3Length), id3Length)
            if bytes.count == id3Length, bytes.starts(with: "TAG".utf8) {
                tail.id3 = bytes
                tail.start -= UInt64(id3Length)
            }
        }
        guard format == .mp3, tail.start >= UInt64(apeFrameLength) else { return tail }
        let footer = try read(tail.start - UInt64(apeFrameLength), apeFrameLength)
        guard footer.count == apeFrameLength, footer.starts(with: "APETAGEX".utf8) else { return tail }
        // 尾标里的长度算上条目和尾标自己,不算头标。
        let length = integer(footer, at: 12) + (integer(footer, at: 20) & 0x8000_0000 == 0 ? 0 : apeFrameLength)
        guard length >= apeFrameLength, UInt64(length) <= tail.start else { return tail }
        let bytes = try read(tail.start - UInt64(length), length)
        guard bytes.count == length, apeItems(bytes) != nil else { return tail }
        tail.ape = bytes
        tail.start -= UInt64(length)
        return tail
    }

    private static func integer(_ data: Data, at offset: Int) -> Int {
        data[offset..<(offset + 4)].reversed().reduce(0) { $0 << 8 | Int($1) }
    }

    private static func littleEndian(_ value: Int) -> Data {
        Data((0..<4).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) })
    }

    // MARK: ID3v1

    /// 各字段位置固定。要改的从标签库刚写的那一份里取(那一份已经按长度截好)。
    private static func id3Tag(_ original: Data, written: Data, changing fields: EmbeddedTagFields) -> Data {
        var result = original
        let written = written.isEmpty ? Data("TAG".utf8) + Data(count: id3Length - 4) + Data([255]) : written
        func take(_ range: Range<Int>) { result.replaceSubrange(range, with: written[range]) }
        if fields.contains(.title) { take(3..<33) }
        if fields.contains(.artist) { take(33..<63) }
        if fields.contains(.album) { take(63..<93) }
        if fields.contains(.year) { take(93..<97) }
        if fields.contains(.comment) { take(97..<125) }
        // 备注占满 30 字节的旧写法没有放音轨号的地方。
        let holdsTrack = original[125] == 0
        if fields.contains(.comment), !holdsTrack { take(125..<127) }
        if fields.contains(.trackNumber), holdsTrack || fields.contains(.comment) { take(125..<127) }
        if fields.contains(.genre) { take(127..<128) }
        return result
    }

    // MARK: APEv2

    private struct APEItem {
        let key: String
        let flags: Data
        let value: Data
        let raw: Data
    }

    private static func apeItems(_ tag: Data) -> [APEItem]? {
        let hasHeader = tag.starts(with: "APETAGEX".utf8) && tag.count >= apeFrameLength * 2
        let end = tag.count - apeFrameLength
        var cursor = hasHeader ? apeFrameLength : 0
        var items: [APEItem] = []
        for _ in 0..<integer(tag, at: end + 16) {
            guard end - cursor >= 9 else { return nil }
            let length = integer(tag, at: cursor)
            guard let keyEnd = tag[(cursor + 8)..<end].firstIndex(of: 0), length <= end - keyEnd - 1,
                  let key = String(data: tag[(cursor + 8)..<keyEnd], encoding: .isoLatin1) else { return nil }
            let next = keyEnd + 1 + length
            items.append(APEItem(key: key, flags: tag.subdata(in: (cursor + 4)..<(cursor + 8)),
                                 value: tag.subdata(in: (keyEnd + 1)..<next), raw: tag.subdata(in: cursor..<next)))
            cursor = next
        }
        return items
    }

    private static func apeField(_ key: String) -> EmbeddedTagFields? {
        switch key.uppercased() {
        case "TITLE": return .title
        case "ARTIST": return .artist
        case "ALBUMARTIST", "ALBUM ARTIST", "ALBUM_ARTIST": return .albumArtist
        case "ALBUM": return .album
        case "GENRE": return .genre
        case "YEAR", "DATE": return .year
        case "TRACK", "TRACKNUMBER": return .trackNumber
        case "DISC", "DISCNUMBER": return .discNumber
        case "COMMENT", "DESCRIPTION": return .comment
        case "COMPOSER": return .composer
        case "BPM", "TEMPO": return .bpm
        case "MOOD": return .mood
        case "LANGUAGE": return .language
        case "LYRICS", "UNSYNCEDLYRICS", "UNSYNCED LYRICS": return .lyrics
        case "COVER ART (FRONT)": return .cover
        default: return nil
        }
    }

    private static func apeTag(_ original: Data, changing fields: EmbeddedTagFields, values: Values) -> Data {
        guard let items = apeItems(original) else { return original }
        var changed = false
        var kept: [Data] = []
        for item in items {
            guard let field = apeField(item.key), fields.contains(field) else { kept.append(item.raw); continue }
            changed = true
            let value: Data
            switch field {
            case .cover:
                guard let cover = values.cover else { continue }
                // 图片前面是一个文件名和分隔的零字节。
                value = (item.value.firstIndex(of: 0).map { Data(item.value[...$0]) } ?? Data([0])) + cover
            case .trackNumber, .discNumber:
                guard let number = values.text[field] else { continue }
                // 「3/9」只改了前面的号。
                value = Data(number.utf8) + (item.value.firstIndex(of: 0x2f).map { Data(item.value[$0...]) } ?? Data())
            default:
                guard let text = values.text[field], !text.isEmpty else { continue }
                value = Data(text.utf8)
            }
            var raw = littleEndian(value.count) + item.flags
            raw += Data(item.key.utf8)
            raw.append(0)
            raw += value
            kept.append(raw)
        }
        guard changed else { return original }
        guard !kept.isEmpty else { return Data() }
        let contents = kept.reduce(into: Data()) { $0 += $1 }
        func frame(_ bytes: Data) -> Data {
            var frame = Data(bytes)
            frame.replaceSubrange(12..<20, with: littleEndian(contents.count + apeFrameLength) + littleEndian(kept.count))
            return frame
        }
        let end = original.count - apeFrameLength
        let hasHeader = original.starts(with: "APETAGEX".utf8) && original.count >= apeFrameLength * 2
        return (hasHeader ? frame(original.prefix(apeFrameLength)) : Data()) + contents + frame(original[end...])
    }
}
