import Foundation

// MP4 / ISO base media (`moov` > `udta`/`meta` > `ilst`) comment, mood, language, composer, BPM and album version items.
extension EmbeddedTagMetadataParser {
    static func parseISOBaseMediaTags(head: Data, tail: Data?) -> EmbeddedTagMetadata? {
        var out = EmbeddedTagMetadata()
        forEachISOItem(head: head, tail: tail) { item, slice, keys in
            applyISOItem(type: item.type, payload: item.payload, in: slice, keys: keys, to: &out)
        }
        return out.isEmpty ? nil : out
    }

    /// 有声书的简介：`ldes`（长简介）优先，其次 `desc`。只给简介用，不并进 `comment`：
    /// 写标签后按注释核对，把它们也算成注释会让「清空注释」核对不过。
    public static func isoBookDescription(head: Data, tail: Data? = nil) -> String? {
        var long: String?, short: String?
        forEachISOItem(head: head, tail: tail) { item, slice, _ in
            switch item.type {
            case 0x6C646573: long = long ?? isoItemTexts(in: slice, range: item.payload).first
            case 0x64657363: short = short ?? isoItemTexts(in: slice, range: item.payload).first
            default: break
            }
        }
        return long ?? short
    }

    private static func forEachISOItem(
        head: Data, tail: Data?,
        _ body: (_ item: (type: UInt32, payload: Range<Int>), _ slice: Data, _ keys: [UInt32: String]) -> Void
    ) {
        let slices = [head, tail].compactMap { $0 }.filter { !$0.isEmpty }
        for slice in slices {
            for moov in isoMoovRanges(in: slice) {
                var metas: [Range<Int>] = []
                for child in isoBoxes(in: slice, range: moov) {
                    if child.type == 0x6D657461 { metas.append(child.payload) }
                    else if child.type == 0x75647461 {
                        metas += isoBoxes(in: slice, range: child.payload).filter { $0.type == 0x6D657461 }.map(\.payload)
                    }
                }
                for meta in metas where meta.count >= 4 {
                    let children = isoBoxes(in: slice, range: (meta.lowerBound + 4)..<meta.upperBound)
                    let keys = children.first { $0.type == 0x6B657973 }.map { isoKeys(in: slice, range: $0.payload) } ?? [:]
                    for list in children where list.type == 0x696C7374 {
                        for item in isoBoxes(in: slice, range: list.payload) { body(item, slice, keys) }
                    }
                }
            }
        }
    }

    private static func applyISOItem(type: UInt32, payload: Range<Int>, in data: Data, keys: [UInt32: String], to out: inout EmbeddedTagMetadata) {
        switch type {
        case 0xA9636D74:
            if let text = isoItemTexts(in: data, range: payload).first, let c = cleanComment(text) { out.comment = out.comment ?? c }
        case 0xA9777274:
            let texts = isoItemTexts(in: data, range: payload)
            if !texts.isEmpty { out.composer = out.composer ?? texts.joined(separator: "; ") }
        case 0x746D706F:
            out.bpm = out.bpm ?? isoItemBPM(in: data, range: payload)
        case 0x2D2D2D2D:
            let subs = isoBoxes(in: data, range: payload)
            let mean = subs.first { $0.type == 0x6D65616E && $0.payload.count >= 4 }
                .flatMap { String(data: data.subdata(in: ($0.payload.lowerBound + 4)..<$0.payload.upperBound), encoding: .utf8) }
            guard mean == nil || mean?.isEmpty == true || mean?.caseInsensitiveCompare("com.apple.iTunes") == .orderedSame,
                  let nameBox = subs.first(where: { $0.type == 0x6E616D65 && $0.payload.count >= 4 }),
                  let name = String(data: data.subdata(in: (nameBox.payload.lowerBound + 4)..<nameBox.payload.upperBound), encoding: .utf8) else { return }
            applyKeyedISOTexts(name: name, texts: isoItemTexts(in: data, range: payload), to: &out)
        default:
            guard var key = keys[type] else { return }
            for prefix in ["com.apple.quicktime.", "com.apple.itunes."] where key.lowercased().hasPrefix(prefix) {
                key = String(key.dropFirst(prefix.count))
            }
            applyKeyedISOTexts(name: key, texts: isoItemTexts(in: data, range: payload), to: &out)
        }
    }

    private static func applyKeyedISOTexts(name: String, texts: [String], to out: inout EmbeddedTagMetadata) {
        guard !texts.isEmpty, !isIgnoredCommentDescriptor(name) else { return }
        switch normalizedKey(name) {
        case "FEATURING", "PERSONNEL":
            for text in texts {
                if let credit = TrackArtistCredit(tag: normalizedKey(name), value: text), !out.artistCredits.contains(credit) {
                    out.artistCredits.append(credit)
                }
            }
        case "MOOD": out.mood = out.mood ?? texts.joined(separator: "; ")
        case "LANGUAGE": out.language = out.language ?? texts.joined(separator: "; ")
        case "COMPOSER": out.composer = out.composer ?? texts.joined(separator: "; ")
        case "COMMENT", "DESCRIPTION":
            if let c = cleanComment(texts[0]) { out.comment = out.comment ?? c }
        case "BPM", "TEMPO": out.bpm = out.bpm ?? parsedBPM(texts[0])
        case let key where AlbumVersionPolicy.tagKeys.contains(key):
            out.albumVersion = out.albumVersion ?? AlbumVersionPolicy.normalized(texts[0])
        default: break
        }
    }

    private static func isoBoxes(in data: Data, range: Range<Int>) -> [(type: UInt32, payload: Range<Int>)] {
        var result: [(UInt32, Range<Int>)] = []
        var cursor = range.lowerBound
        while cursor + 8 <= range.upperBound {
            let size32 = UInt32(bitPattern: Int32(truncatingIfNeeded: readUInt32BE(data, at: cursor)))
            let type = UInt32(bitPattern: Int32(truncatingIfNeeded: readUInt32BE(data, at: cursor + 4)))
            var header = 8, size = Int(size32)
            if size32 == 1 {
                guard cursor + 16 <= range.upperBound, let wide = Int(exactly: readUInt64BE(data, at: cursor + 8)) else { break }
                size = wide; header = 16
            } else if size32 == 0 { size = range.upperBound - cursor }
            guard size >= header, size <= range.upperBound - cursor else { break }
            result.append((type, (cursor + header)..<(cursor + size)))
            cursor += size
        }
        return result
    }

    private static func isoMoovRanges(in data: Data) -> [Range<Int>] {
        let top = isoBoxes(in: data, range: 0..<data.count).filter { $0.type == 0x6D6F6F76 }.map(\.payload)
        if !top.isEmpty { return top }
        let moovSig = Data("moov".utf8)
        let childTypes: Set<UInt32> = [0x6D766864, 0x7472616B, 0x75647461, 0x6D657461, 0x6D766578]
        var found: [Range<Int>] = []
        var search = 4
        while search <= data.count - 12, let hit = data.range(of: moovSig, in: search..<data.count) {
            let start = hit.lowerBound - 4
            let boxes = isoBoxes(in: data, range: start..<data.count)
            if let first = boxes.first, first.type == 0x6D6F6F76,
               let child = isoBoxes(in: data, range: first.payload).first, childTypes.contains(child.type) {
                found.append(first.payload); search = first.payload.upperBound
            } else { search = hit.lowerBound + 1 }
        }
        return found
    }

    private static func isoKeys(in data: Data, range: Range<Int>) -> [UInt32: String] {
        guard range.count >= 8 else { return [:] }
        let count = readUInt32BE(data, at: range.lowerBound + 4)
        guard count > 0, count <= (range.count - 8) / 8 else { return [:] }
        var cursor = range.lowerBound + 8, map: [UInt32: String] = [:]
        for idx in 1...count {
            guard cursor + 8 <= range.upperBound else { return [:] }
            let entrySize = readUInt32BE(data, at: cursor)
            guard entrySize >= 8, entrySize <= range.upperBound - cursor else { return [:] }
            if let key = String(data: data.subdata(in: (cursor + 8)..<(cursor + entrySize)), encoding: .utf8) {
                map[UInt32(idx)] = key
            }
            cursor += entrySize
        }
        return map
    }

    private static func isoItemTexts(in data: Data, range: Range<Int>) -> [String] {
        var result: [String] = []
        for box in isoBoxes(in: data, range: range) where box.type == 0x64617461 && box.payload.count > 8 {
            let kind = UInt32(bitPattern: Int32(truncatingIfNeeded: readUInt32BE(data, at: box.payload.lowerBound))) & 0x00FF_FFFF
            let bytes = data.subdata(in: (box.payload.lowerBound + 8)..<box.payload.upperBound)
            let decoded: String? = if [2, 5].contains(kind) || (bytes.count >= 2 && ([0xFE, 0xFF].contains(bytes[0]) && [0xFE, 0xFF].contains(bytes[1]) && bytes[0] != bytes[1])) {
                TextEncodingRepair.bestDecoding(of: bytes, encodings: [.utf16, .utf16BigEndian, .utf16LittleEndian])
            } else if [0, 1, 3, 4].contains(kind) {
                TextEncodingRepair.bestDecoding(of: bytes, encodings: TextEncodingRepair.legacyTextEncodings)
            } else { nil }
            if let text = decoded?.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\0\u{FEFF}"))), !text.isEmpty {
                result.append(TextEncodingRepair.repaired(text) ?? text)
            }
        }
        return result
    }

    private static func isoItemBPM(in data: Data, range: Range<Int>) -> Int? {
        for box in isoBoxes(in: data, range: range) where box.type == 0x64617461 && box.payload.count > 8 {
            let kind = UInt32(bitPattern: Int32(truncatingIfNeeded: readUInt32BE(data, at: box.payload.lowerBound))) & 0x00FF_FFFF
            let raw = data[(box.payload.lowerBound + 8)..<box.payload.upperBound]
            if [0, 21, 22].contains(kind), (1...4).contains(raw.count) {
                let value = raw.reduce(0) { ($0 << 8) | Int($1) }
                if value > 0 { return value }
            }
        }
        return isoItemTexts(in: data, range: range).first.flatMap(parsedBPM)
    }
}
