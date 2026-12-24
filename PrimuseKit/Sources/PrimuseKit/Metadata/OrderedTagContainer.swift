import Foundation

/// Physical, ordered tag entries used when editing one of several attachments.
/// Unknown entries stay opaque. Reject layouts we cannot rewrite without moving audio.
public enum OrderedTagContainer {
    public enum Failure: Error, Equatable {
        /// 文件的标签结构不搬动音频数据就改不了。`check` 是没过的那一项检查(如 `flac.signature`:FLAC 前面还带着 ID3),
        /// 只用来记日志;这类失败再写几次都一样。
        case unsupportedLayout(check: String)
        case invalidEntry, staleEntry

        /// 标签结构写不了时没过的那一项检查;别的失败为 nil。
        public var unsupportedLayoutCheck: String? {
            if case .unsupportedLayout(let check) = self { return check }
            return nil
        }
    }

    public struct Item: Equatable, Sendable {
        public let ordinal: Int
        public let key: String
        public let payload: Data
        public let flags: UInt16
        public let majorVersion: Int
        public let metadataKey: String?

        public init(ordinal: Int, key: String, payload: Data, flags: UInt16 = 0, majorVersion: Int = 0, metadataKey: String? = nil) {
            self.ordinal = ordinal
            self.key = key
            self.payload = payload
            self.flags = flags
            self.majorVersion = majorVersion
            self.metadataKey = metadataKey
        }
    }

    private struct Span {
        let key: String
        let start: Int
        let body: Range<Int>
        var flags: UInt16 = 0
    }

    struct Box {
        let key: String
        let start: Int
        let body: Range<Int>
        var range: Range<Int> { start..<body.upperBound }
    }

    static func value(_ data: Data, _ offset: Int, _ count: Int) -> Int {
        data[offset..<(offset + count)].reduce(0) { ($0 << 8) | Int($1) }
    }

    static func integer(_ value: Int, bytes: Int) -> Data {
        Data((0..<bytes).reversed().map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) })
    }

    static func boxes(_ data: Data, in bounds: Range<Int>) throws -> [Box] {
        var cursor = bounds.lowerBound
        var result: [Box] = []
        while cursor < bounds.upperBound {
            guard bounds.upperBound - cursor >= 8 else { throw Failure.unsupportedLayout(check: "mp4.boxHeader") }
            let key = String(data: data[(cursor + 4)..<(cursor + 8)], encoding: .isoLatin1)
            var length = value(data, cursor, 4)
            var header = 8
            if length == 1 {
                guard bounds.upperBound - cursor >= 16, data[cursor + 8] < 128 else { throw Failure.unsupportedLayout(check: "mp4.largeBoxSize") }
                length = value(data, cursor + 8, 8)
                header = 16
            } else if length == 0 {
                length = bounds.upperBound - cursor
            }
            guard let key, length >= header, length <= bounds.upperBound - cursor else { throw Failure.unsupportedLayout(check: "mp4.boxLength") }
            result.append(Box(key: key, start: cursor, body: (cursor + header)..<(cursor + length)))
            cursor += length
        }
        return result
    }

    static func mp4Paths(_ data: Data) throws -> [[Box]] {
        let top = try boxes(data, in: 0..<data.count)
        guard !top.contains(where: { $0.key == "moof" }) else { throw Failure.unsupportedLayout(check: "mp4.fragmented") }
        guard top.filter({ $0.key == "moov" }).count == 1,
              let movie = top.first(where: { $0.key == "moov" }) else { throw Failure.unsupportedLayout(check: "mp4.moovCount") }
        let movieChildren = try boxes(data, in: movie.body)
        guard !movieChildren.contains(where: { $0.key == "mvex" || $0.key == "cmov" }) else { throw Failure.unsupportedLayout(check: "mp4.mvexOrCmov") }
        var paths: [[Box]] = []
        var parents = [([movie], movieChildren)]
        for udta in movieChildren where udta.key == "udta" {
            parents.append(([movie, udta], try boxes(data, in: udta.body)))
        }
        for (parents, children) in parents {
            for meta in children where meta.key == "meta" && meta.body.count >= 4 {
                let entries = try boxes(data, in: (meta.body.lowerBound + 4)..<meta.body.upperBound)
                for list in entries where list.key == "ilst" { paths.append(parents + [meta, list]) }
            }
        }
        return paths.sorted { ($0.last?.start ?? 0) < ($1.last?.start ?? 0) }
    }

    private struct Layout {
        var spans: [Span]
        var version = 0
        var end: Int
        var path: [Box] = []
    }

    private static func layout(_ data: Data, format: AudioFormat, pathIndex: Int = 0) throws -> Layout {
        switch format {
        case .m4a, .alac:
            let paths = try mp4Paths(data)
            guard paths.indices.contains(pathIndex) else { throw Failure.unsupportedLayout(check: "mp4.noIlst") }
            let path = paths[pathIndex]
            guard let list = path.last else { throw Failure.unsupportedLayout(check: "mp4.emptyPath") }
            let spans = try boxes(data, in: list.body).map { Span(key: $0.key, start: $0.start, body: $0.body) }
            return Layout(spans: spans, end: list.body.upperBound, path: path)
        case .flac:
            guard data.starts(with: "fLaC".utf8) else { throw Failure.unsupportedLayout(check: "flac.signature") }
            var cursor = 4
            var spans: [Span] = []
            while data.count - cursor >= 4 {
                let type = data[cursor] & 127
                let length = value(data, cursor + 1, 3)
                guard length <= data.count - cursor - 4, type < 127,
                      !spans.isEmpty || (type == 0 && length == 34) else { throw Failure.unsupportedLayout(check: "flac.metadataBlock") }
                spans.append(Span(key: String(type), start: cursor, body: (cursor + 4)..<(cursor + 4 + length)))
                let last = data[cursor] & 128 != 0
                cursor += 4 + length
                if last { return Layout(spans: spans, end: cursor) }
            }
            throw Failure.unsupportedLayout(check: "flac.noLastBlock")
        case .mp3:
            guard data.count >= 10, data.starts(with: "ID3".utf8) else { throw Failure.unsupportedLayout(check: "id3.header") }
            guard (2...4).contains(data[3]) else { throw Failure.unsupportedLayout(check: "id3.version") }
            // 不同步化、扩展头、尾标这些头部标志都没法原地改写。
            guard data[5] == 0 else { throw Failure.unsupportedLayout(check: "id3.headerFlags") }
            let version = Int(data[3])
            let length = try syncSize(data, at: 6)
            guard length <= data.count - 10 else { throw Failure.unsupportedLayout(check: "id3.tagLength") }
            let end = length + 10
            let keyLength = version == 2 ? 3 : 4
            let headerLength = version == 2 ? 6 : 10
            var cursor = 10
            var spans: [Span] = []
            while cursor < end, data[cursor] != 0 {
                guard end - cursor >= headerLength,
                      data[cursor..<(cursor + keyLength)].allSatisfy({ (65...90).contains($0) || (48...57).contains($0) }),
                      let key = String(data: data[cursor..<(cursor + keyLength)], encoding: .ascii) else { throw Failure.unsupportedLayout(check: "id3.frameID") }
                let size = version == 4 ? try syncSize(data, at: cursor + 4) : value(data, cursor + keyLength, keyLength)
                guard size > 0, size <= end - cursor - headerLength else { throw Failure.unsupportedLayout(check: "id3.frameSize") }
                let flags = version == 2 ? 0 : UInt16(value(data, cursor + 8, 2))
                spans.append(Span(key: key, start: cursor, body: (cursor + headerLength)..<(cursor + headerLength + size), flags: flags))
                cursor += headerLength + size
            }
            guard data[cursor..<end].allSatisfy({ $0 == 0 }) else { throw Failure.unsupportedLayout(check: "id3.padding") }
            return Layout(spans: spans, version: version, end: end)
        default: throw Failure.unsupportedLayout(check: "format")
        }
    }

    private static func syncSize(_ data: Data, at offset: Int) throws -> Int {
        let bytes = data[offset..<(offset + 4)]
        guard bytes.allSatisfy({ $0 < 128 }) else { throw Failure.unsupportedLayout(check: "id3.syncsafeSize") }
        return bytes.reduce(0) { ($0 << 7) | Int($1) }
    }

    private static func syncBytes(_ size: Int) throws -> Data {
        guard size <= 0x0fffffff else { throw Failure.invalidEntry }
        return Data([21, 14, 7, 0].map { UInt8((size >> $0) & 127) })
    }

    /// Materialize only the original tag bytes before a tag library writes in place.
    /// A memory map of the full media object would observe those writes.
    public static func tagSnapshot(in data: Data, format: AudioFormat) throws -> Data {
        switch format {
        case .m4a, .alac:
            let top = try boxes(data, in: 0..<data.count)
            guard let movie = top.first(where: { $0.key == "moov" }) else { throw Failure.unsupportedLayout(check: "mp4.noMoov") }
            return data.subdata(in: movie.range)
        case .mp3:
            guard data.starts(with: "ID3".utf8) else { return Data() }
            guard data.count >= 10 else { throw Failure.unsupportedLayout(check: "id3.truncatedHeader") }
            let end = 10 + (try syncSize(data, at: 6)) + (data[5] & 0x10 == 0 ? 0 : 10)
            guard end <= data.count else { throw Failure.unsupportedLayout(check: "id3.tagLength") }
            return data.subdata(in: 0..<end)
        case .flac:
            let tag = try layout(data, format: format)
            return data.subdata(in: 0..<tag.end)
        default: throw Failure.unsupportedLayout(check: "format")
        }
    }

    public static func items(in data: Data, format: AudioFormat) throws -> [Item] {
        if format == .mp3, !data.starts(with: "ID3".utf8) {
            // A legal MPEG audio frame header, with no leading ID3 tag.
            guard data.count >= 4, data[0] == 0xff, data[1] & 0xe0 == 0xe0,
                  data[1] & 0x18 != 0x08, data[1] & 0x06 != 0,
                  data[2] & 0xf0 != 0xf0, data[2] & 0x0c != 0x0c else { throw Failure.unsupportedLayout(check: "mpeg.frameHeader") }
            return []
        }
        let pathCount = format == .m4a || format == .alac ? try mp4Paths(data).count : 1
        var items: [Item] = []
        for pathIndex in 0..<pathCount {
            let layout = try layout(data, format: format, pathIndex: pathIndex)
            let keys = try mdtaKeys(data, layout: layout)
            for span in layout.spans {
                let metadataKey = keys.isEmpty ? nil : keys[value(data, span.start + 4, 4)]
                items.append(Item(ordinal: items.count, key: span.key, payload: data.subdata(in: span.body),
                                  flags: span.flags, majorVersion: layout.version, metadataKey: metadataKey))
            }
        }
        return items
    }

    private static func mdtaKeys(_ data: Data, layout: Layout) throws -> [Int: String] {
        guard layout.path.count >= 2 else { return [:] }
        let meta = layout.path[layout.path.count - 2]
        guard let keys = try boxes(data, in: (meta.body.lowerBound + 4)..<meta.body.upperBound)
            .first(where: { $0.key == "keys" }) else { return [:] }
        guard keys.body.count >= 8 else { throw Failure.unsupportedLayout(check: "mp4.keysHeader") }
        let entries = try boxes(data, in: (keys.body.lowerBound + 8)..<keys.body.upperBound)
        guard entries.count == value(data, keys.body.lowerBound + 4, 4) else { throw Failure.unsupportedLayout(check: "mp4.keysCount") }
        var names: [Int: String] = [:]
        for (index, entry) in entries.enumerated() {
            names[index + 1] = String(data: data[entry.body], encoding: .utf8) ?? String(data: data[entry.body], encoding: .isoLatin1)
        }
        return names
    }

    static func box(key: String, payload: Data) throws -> Data {
        guard let keyData = key.data(using: .isoLatin1), keyData.count == 4,
              payload.count <= Int(UInt32.max) - 8 else { throw Failure.invalidEntry }
        return integer(payload.count + 8, bytes: 4) + keyData + payload
    }

    public static func replacing(in data: Data, format: AudioFormat, replacements: [Int: Data?], appending: [Item] = []) throws -> Data {
        if replacements.isEmpty && appending.isEmpty { return data }
        if format == .m4a || format == .alac {
            let paths = try mp4Paths(data)
            var groups: [Range<Int>] = []
            var total = 0
            var insertionPath: Int?
            for index in paths.indices {
                let layout = try layout(data, format: format, pathIndex: index)
                groups.append(total..<(total + layout.spans.count))
                total += layout.spans.count
                if insertionPath == nil, try mdtaKeys(data, layout: layout).isEmpty { insertionPath = index }
            }
            guard replacements.keys.allSatisfy({ (0..<total).contains($0) }),
                  appending.isEmpty || (insertionPath != nil && appending.allSatisfy({ $0.metadataKey == nil })) else {
                throw Failure.staleEntry
            }
            var result = data
            for index in groups.indices.reversed() {
                let group = groups[index]
                let edits = replacements.reduce(into: [Int: Data?]()) { output, entry in
                    if group.contains(entry.key) { output.updateValue(entry.value, forKey: entry.key - group.lowerBound) }
                }
                let additions = index == insertionPath ? appending : []
                if !edits.isEmpty || !additions.isEmpty {
                    result = try replacingGroup(in: result, format: format, pathIndex: index, replacements: edits, appending: additions)
                }
            }
            return result
        }
        return try replacingGroup(in: data, format: format, pathIndex: 0, replacements: replacements, appending: appending)
    }

    static func replacingID3Frames(in data: Data, bodies: [Int: Data?], names: [Int: String]) throws -> Data {
        guard names.keys.allSatisfy(bodies.keys.contains) else { throw Failure.staleEntry }
        return try replacingGroup(in: data, format: .mp3, pathIndex: 0, replacements: bodies, appending: [], frameNames: names)
    }

    static func promotingID3Frame(in data: Data, from ordinal: Int, before first: Int) throws -> Data {
        let spans = try layout(data, format: .mp3).spans
        guard spans.indices.contains(ordinal), spans.indices.contains(first) else { throw Failure.staleEntry }
        guard first < ordinal else { return data }
        let source = spans[ordinal]
        let start = spans[first].start
        return data[..<start] + data[source.start..<source.body.upperBound]
            + data[start..<source.start] + data[source.body.upperBound...]
    }

    private static func replacingGroup(in data: Data, format: AudioFormat, pathIndex: Int,
                                       replacements: [Int: Data?], appending: [Item], frameNames: [Int: String] = [:]) throws -> Data {
        let layout = try layout(data, format: format, pathIndex: pathIndex)
        guard replacements.keys.allSatisfy(layout.spans.indices.contains) else { throw Failure.staleEntry }
        var contents = Data()
        var lastFLACHeader: Int?
        for (ordinal, span) in layout.spans.enumerated() {
            if let replacement = replacements[ordinal], replacement == nil {
                guard format != .flac || ordinal > 0 else { throw Failure.invalidEntry }
                continue
            }
            let start = contents.count
            if let replacement = replacements[ordinal], let payload = replacement {
                switch format {
                case .m4a, .alac: contents += try box(key: span.key, payload: payload)
                case .flac:
                    guard payload.count <= 0xffffff else { throw Failure.invalidEntry }
                    contents.append(data[span.start] & 127)
                    contents += integer(payload.count, bytes: 3)
                    contents += payload
                case .mp3:
                    let keyLength = layout.version == 2 ? 3 : 4
                    guard span.flags == 0, payload.count <= (layout.version == 2 ? 0xffffff : Int(UInt32.max)) else {
                        throw Failure.unsupportedLayout(check: "id3.frameFlags")
                    }
                    if let name = frameNames[ordinal] {
                        guard let id = name.data(using: .ascii), id.count == keyLength,
                              id.allSatisfy({ (65...90).contains($0) || (48...57).contains($0) }) else { throw Failure.invalidEntry }
                        contents += id
                    } else {
                        contents += data[span.start..<(span.start + keyLength)]
                    }
                    contents += layout.version == 4 ? try syncBytes(payload.count) : integer(payload.count, bytes: keyLength)
                    if layout.version != 2 { contents += Data([0, 0]) }
                    contents += payload
                default: throw Failure.unsupportedLayout(check: "format")
                }
            } else { contents += data[span.start..<span.body.upperBound] }
            if format == .flac {
                contents[start] &= 127
                lastFLACHeader = start
            }
        }
        for item in appending {
            switch format {
            case .m4a, .alac: contents += try box(key: item.key, payload: item.payload)
            case .mp3:
                let keyLength = layout.version == 2 ? 3 : 4
                guard let key = item.key.data(using: .ascii), key.count == keyLength, !item.payload.isEmpty,
                      item.majorVersion == 0 || item.majorVersion == layout.version,
                      item.payload.count <= (layout.version == 2 ? 0xffffff : Int(UInt32.max)) else { throw Failure.unsupportedLayout(check: "id3.appendedFrame") }
                contents += key
                contents += layout.version == 4 ? try syncBytes(item.payload.count) : integer(item.payload.count, bytes: keyLength)
                if layout.version != 2 { contents += integer(Int(item.flags), bytes: 2) }
                contents += item.payload
            case .flac:
                guard let type = UInt8(item.key), (1..<127).contains(type), item.payload.count <= 0xffffff else {
                    throw Failure.invalidEntry
                }
                lastFLACHeader = contents.count
                contents.append(type)
                contents += integer(item.payload.count, bytes: 3)
                contents += item.payload
            default: throw Failure.unsupportedLayout(check: "format")
            }
        }
        switch format {
        case .flac:
            guard let lastFLACHeader else { throw Failure.invalidEntry }
            contents[lastFLACHeader] |= 128
            return data.prefix(4) + contents + data[layout.end...]
        case .mp3:
            let length = max(contents.count, layout.end - 10)
            return data.prefix(6) + (try syncBytes(length)) + contents + Data(count: length - contents.count) + data[layout.end...]
        case .m4a, .alac:
            guard let list = layout.path.last else { throw Failure.unsupportedLayout(check: "mp4.emptyPath") }
            return try replacing(list, under: layout.path, with: try box(key: list.key, payload: contents), in: data)
        default: throw Failure.unsupportedLayout(check: "format")
        }
    }

    /// 换掉 `path` 末尾那个盒子,上层各盒子的长度跟着改;音频的位置不动。
    private static func replacing(_ list: Box, under path: [Box], with replacement: Data, in data: Data) throws -> Data {
        guard let movie = path.first else { throw Failure.unsupportedLayout(check: "mp4.emptyPath") }
        var rewritten = replacement
        var child = list
        for parent in path.dropLast().reversed() {
            let payload = data[parent.body.lowerBound..<child.start] + rewritten + data[child.body.upperBound..<parent.body.upperBound]
            rewritten = try box(key: parent.key, payload: payload)
            child = parent
        }
        if rewritten.count == movie.range.count || movie.body.upperBound == data.count {
            return data[..<movie.start] + rewritten + data[movie.body.upperBound...]
        }
        // Keep every media offset (including co64) stable. The original movie atom
        // becomes free space and the replacement goes after the final top-level box.
        let top = try boxes(data, in: 0..<data.count)
        guard let last = top.last else { throw Failure.unsupportedLayout(check: "mp4.noTopBox") }
        var result = data
        if value(data, last.start, 4) == 0 {
            guard last.range.count <= Int(UInt32.max) else { throw Failure.unsupportedLayout(check: "mp4.lastBoxSize") }
            result.replaceSubrange(last.start..<(last.start + 4), with: integer(last.range.count, bytes: 4))
        }
        result.replaceSubrange((movie.start + 4)..<(movie.start + 8), with: "free".utf8)
        result.replaceSubrange(movie.body, with: Data(count: movie.body.count))
        result += rewritten
        return result
    }
}

// MARK: 整组换掉

extension OrderedTagContainer {
    /// 整个 ID3v2 标签换成这些帧;`header` 是标签开头的六个字节(版本和标志)。原来的长度放得下时不变短。
    static func replacingID3Tag(in data: Data, header: Data, frames: [Item]) throws -> Data {
        // 标签库发现没有内容可存时会把整个标签去掉,这时在最前面补一个。
        let hasTag = data.starts(with: "ID3".utf8)
        if !hasTag, frames.isEmpty { return data }
        let end = hasTag ? try layout(data, format: .mp3).end : 0
        let bytes = Data(header)
        guard bytes.count == 6, bytes.starts(with: "ID3".utf8), (2...4).contains(bytes[3]), bytes[5] == 0 else {
            throw Failure.unsupportedLayout(check: "id3.header")
        }
        let version = Int(bytes[3])
        let keyLength = version == 2 ? 3 : 4
        var contents = Data()
        for frame in frames {
            guard let key = frame.key.data(using: .ascii), key.count == keyLength, !frame.payload.isEmpty,
                  frame.payload.count <= (version == 2 ? 0xffffff : Int(UInt32.max)) else { throw Failure.invalidEntry }
            contents += key
            contents += version == 4 ? try syncBytes(frame.payload.count) : integer(frame.payload.count, bytes: keyLength)
            if version != 2 { contents += integer(Int(frame.flags), bytes: 2) }
            contents += frame.payload
        }
        let length = max(contents.count, end - 10)
        return bytes + (try syncBytes(length)) + contents + Data(count: length - contents.count) + data[(data.startIndex + end)...]
    }

    /// 音频之前的元数据块整组换掉;第一块必须是流信息。
    static func replacingFLACBlocks(in data: Data, blocks: [Item]) throws -> Data {
        let end = try layout(data, format: .flac).end
        guard blocks.first?.key == "0" else { throw Failure.invalidEntry }
        var contents = Data()
        for (index, block) in blocks.enumerated() {
            guard let type = UInt8(block.key), type < 127, block.payload.count <= 0xffffff else { throw Failure.invalidEntry }
            contents.append(index == blocks.count - 1 ? type | 128 : type)
            contents += integer(block.payload.count, bytes: 3)
            contents += block.payload
        }
        return data.prefix(4) + contents + data[end...]
    }

    /// iTunes 标签列表(moov/udta/meta/ilst)整个换掉。连同后面紧跟的空白盒子放得下时原地换,别处的偏移都不动。
    static func replacingITunesList(in data: Data, contents: Data) throws -> Data {
        guard let path = try mp4Paths(data).first(where: { $0.count == 4 }), let list = path.last else {
            throw Failure.unsupportedLayout(check: "mp4.noIlst")
        }
        let meta = path[2]
        var end = list.range.upperBound
        for box in try boxes(data, in: (meta.body.lowerBound + 4)..<meta.body.upperBound)
        where box.start == end && (box.key == "free" || box.key == "skip") { end = box.range.upperBound }
        let written = try box(key: list.key, payload: contents)
        let rest = end - list.start - written.count
        guard rest == 0 || rest >= 8 else { return try replacing(list, under: path, with: written, in: data) }
        let padding = rest == 0 ? Data() : try box(key: "free", payload: Data(count: rest - 8))
        return data[..<list.start] + written + padding + data[end...]
    }
}

/// 音频文件里装着标签的那一部分。改标签只在这上面做,音频数据留在盘上:一本有声书、一张整轨无损有几百 MB,
/// 整个文件放进内存改写要占它的两三倍,手机上会被系统直接结束。
///
/// MP3、FLAC 是文件开头的标签加上音频最前面一小段;MP4 是整个文件,只是每个 `mdat` 换成一个空盒子占位
/// (标签的改写从不移动 `mdat`,见 `OrderedTagContainer.replacing`)。
public struct AudioTagImage {
    /// 写回时文件依次由哪几段组成:`tags` 是改好的那一份里的范围,`audio` 是旧文件里的范围。
    public enum Piece: Equatable, Sendable {
        case tags(Range<Int>), audio(Range<Int>)
    }

    /// 标签后面跟着留一小段音频:逐帧计时的歌词要看第一帧有多长(在 64 KB 以内找)。
    static let leadingAudioBytes = 128 * 1_024

    public let bytes: Data
    private let audio: [Range<Int>]
    /// MP4:每个 `mdat` 的占位在 `bytes` 里从哪开始。
    private let placeholders: [Int]
    private let isMP4: Bool

    /// 分不出标签在哪(没有标签头、结构不认识)、或者本来就没有多少音频时为 nil,按整个文件处理。
    public init?(_ file: Data, format: AudioFormat) {
        guard file.startIndex == 0 else { return nil }
        switch format {
        case .mp3, .flac:
            guard format == .flac || file.starts(with: "ID3".utf8),
                  let tags = try? OrderedTagContainer.tagSnapshot(in: file, format: format) else { return nil }
            let kept = tags.count + Self.leadingAudioBytes
            guard kept < file.count else { return nil }
            bytes = file.subdata(in: 0..<kept)
            audio = [kept..<file.count]
            placeholders = []
            isMP4 = false
        case .m4a, .alac:
            guard let boxes = try? OrderedTagContainer.boxes(file, in: 0..<file.count) else { return nil }
            var kept = Data()
            var media: [Range<Int>] = []
            var starts: [Int] = []
            for box in boxes {
                guard box.key == "mdat" else { kept += file[box.range]; continue }
                // 长度写 0 是「一直到文件末尾」:后面要接东西时得把长度补上,占位的盒子做不到。
                guard OrderedTagContainer.value(file, box.start, 4) != 0 else { return nil }
                starts.append(kept.count)
                kept += OrderedTagContainer.integer(8, bytes: 4) + Data("mdat".utf8)
                media.append(box.range)
            }
            guard !media.isEmpty else { return nil }
            bytes = kept
            audio = media
            placeholders = starts
            isMP4 = true
        default: return nil
        }
    }

    /// 改好的那一份与留在盘上的音频怎么拼;音频那几处对不上(不该发生)时为 nil。
    public func pieces(of edited: Data) -> [Piece]? {
        guard edited.startIndex == 0 else { return nil }
        guard isMP4 else {
            guard edited.count >= Self.leadingAudioBytes,
                  edited.suffix(Self.leadingAudioBytes) == bytes.suffix(Self.leadingAudioBytes) else { return nil }
            var pieces: [Piece] = [.tags(0..<edited.count)]
            for range in audio { pieces.append(.audio(range)) }
            return pieces
        }
        guard let boxes = try? OrderedTagContainer.boxes(edited, in: 0..<edited.count) else { return nil }
        let media = boxes.filter { $0.key == "mdat" }
        // 音轨里记着每段音频在文件里的绝对位置:`mdat` 挪了地方就放不出声,这样的改动不能照拼。
        guard media.map(\.start) == placeholders, media.allSatisfy(\.body.isEmpty) else { return nil }
        var pieces: [Piece] = []
        var cursor = 0
        for (box, range) in zip(media, audio) {
            if cursor < box.start { pieces.append(.tags(cursor..<box.start)) }
            pieces.append(.audio(range))
            cursor = box.range.upperBound
        }
        if cursor < edited.count { pieces.append(.tags(cursor..<edited.count)) }
        return pieces
    }
}

extension OrderedTagContainer {
    /// 改文件里的标签:`edit` 拿到的是装着标签的那一部分(见 `AudioTagImage`;分不出来时是整个文件),返回改好的;
    /// 音频按块从旧文件拷到新文件,写齐了再替换。返回 nil 或者没有变化时不动文件,这里返回 false。
    @discardableResult
    public static func rewriteTags(at url: URL, format: AudioFormat, edit: (Data) throws -> Data?) throws -> Bool {
        let file = try Data(contentsOf: url, options: .mappedIfSafe)
        if let image = AudioTagImage(file, format: format) {
            guard let edited = try edit(image.bytes), edited != image.bytes else { return false }
            if let pieces = image.pieces(of: edited) {
                try write(pieces, tags: edited, audio: file, replacing: url)
                return true
            }
        }
        guard let edited = try edit(file), edited != file else { return false }
        try edited.write(to: url, options: .atomic)
        return true
    }

    private static func write(_ pieces: [AudioTagImage.Piece], tags: Data, audio file: Data, replacing url: URL) throws {
        let temporary = url.deletingLastPathComponent()
            .appendingPathComponent(".primuse-tag-edit-\(UUID().uuidString)")
            .appendingPathExtension(url.pathExtension)
        guard FileManager.default.createFile(atPath: temporary.path, contents: nil) else {
            // 旁边建不了文件(只读目录、不让新建的挂载盘):交给系统的原子写入,它会另找地方。
            var whole = Data()
            for piece in pieces {
                switch piece {
                case .tags(let range): whole += tags[range]
                case .audio(let range): whole += file[range]
                }
            }
            try whole.write(to: url, options: .atomic)
            return
        }
        do {
            try append(pieces, tags: tags, audio: file, to: temporary)
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temporary)
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }

    private static func append(_ pieces: [AudioTagImage.Piece], tags: Data, audio file: Data, to url: URL) throws {
        let output = try FileHandle(forWritingTo: url)
        defer { try? output.close() }
        let chunk = 1 << 20
        for piece in pieces {
            switch piece {
            case .tags(let range):
                try output.write(contentsOf: tags[range])
            case .audio(let range):
                for start in stride(from: range.lowerBound, to: range.upperBound, by: chunk) {
                    try output.write(contentsOf: file[start..<min(start + chunk, range.upperBound)])
                }
            }
        }
        try output.synchronize()
    }
}
