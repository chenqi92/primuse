import Foundation

/// 按段读一个文件、找它内嵌的封面,找下来是什么结果。
public enum EmbeddedCoverSearch: Equatable, Sendable {
    case found(Data)
    /// 放标签的地方看全了,里面没有封面。
    case absent
    /// 没看全,说不准有没有:标签或图太大、不知道文件多大、认不得的排法。不能当成没有封面。
    case incomplete
}

/// 只取 MP4 里的封面:顺着 moov → udta → meta → ilst → covr 的盒头走过去,读图的那一段。
///
/// moov 里的样本表随时长增长,几个小时的整本有声书光它就有好几 MB;为一张封面不必把它整个读下来。
public enum ISOBaseMediaCoverReader {
    /// 读盒头时顺带多读这么多:普通一首歌的样本表和它后面的标签多半一起回来,不用一个盒头一个请求。
    static let readAheadByteCount: Int64 = 64 * 1024
    static let maximumPictureByteCount: Int64 = 32 * 1024 * 1024
    private static let maximumBoxCount = 512

    /// `head` 是已经读到的文件开头,里面有的不再读。
    public static func read(
        head: Data, fileSize: Int64, fetch: (Int64, Int64) async throws -> Data
    ) async throws -> EmbeddedCoverSearch {
        guard fileSize >= 8, head.count >= 8 else { return .incomplete }
        var window = Data()
        var windowOffset: Int64 = 0
        var boxCount = 0
        var sawEverything = true

        /// 开头、上一次多读回来的那一段里有的直接用,其余去读。
        func bytes(at offset: Int64, count: Int, readsAhead: Bool) async throws -> Data {
            var result = Data()
            while result.count < count {
                try Task.checkCancellation()
                let next = offset + Int64(result.count)
                let missing = count - result.count
                if let known = slice(of: head, startingAt: 0, from: next, count: missing)
                    ?? slice(of: window, startingAt: windowOffset, from: next, count: missing) {
                    result.append(known)
                    continue
                }
                // 图一次要齐:读不起的话第一段都不会开始读。
                let wanted = readsAhead ? max(Int64(missing), readAheadByteCount) : Int64(missing)
                let length = min(wanted, fileSize - next)
                guard length > 0 else { throw ISOBaseMediaRangeReader.ReadError.incompleteRange }
                let part = try await fetch(next, length)
                guard !part.isEmpty, Int64(part.count) <= length else {
                    throw ISOBaseMediaRangeReader.ReadError.incompleteRange
                }
                if readsAhead {
                    window = part
                    windowOffset = next
                } else {
                    result.append(part)
                }
            }
            return result
        }

        /// 在 `container` 这种盒子里挨个往下找,找到图就停。有看不懂、没看到的地方记进 `sawEverything`。
        func picture(in container: String, _ range: Range<Int64>) async throws -> Data? {
            var cursor = range.lowerBound
            if container == "meta", range.upperBound - cursor >= 8 {
                // iTunes 的 meta 开头有 4 字节版本号;老 QuickTime 的没有,一上来就是 hdlr。
                let lead = try await bytes(at: cursor, count: 8, readsAhead: true)
                if !lead.suffix(4).elementsEqual("hdlr".utf8) { cursor += 4 }
            }
            while range.upperBound - cursor >= 8 {
                boxCount += 1
                let remaining = range.upperBound - cursor
                let header = try await bytes(at: cursor, count: Int(min(16, remaining)), readsAhead: true)
                guard boxCount <= maximumBoxCount, case .box(let box) = ISOBaseMediaTopLevelBoxWalk.parseHeader(
                    header, remaining: remaining, isFirstBox: false
                ) else {
                    sawEverything = false
                    return nil
                }
                let payload = (cursor + Int64(box.headerSize))..<(cursor + box.size)
                cursor += box.size
                switch (container, box.type) {
                case ("moov", "udta"), ("moov", "meta"), ("udta", "meta"), ("meta", "ilst"), ("ilst", "covr"):
                    if let found = try await picture(in: box.type, payload) { return found }
                case ("covr", "data"):
                    // 前 8 字节是图的类型和语言。
                    let length = payload.upperBound - payload.lowerBound - 8
                    if length > maximumPictureByteCount {
                        sawEverything = false
                    } else if length > 0 {
                        return try await bytes(at: payload.lowerBound + 8, count: Int(length), readsAhead: false)
                    }
                case ("meta", "keys"), ("meta", "ID32"):
                    // 按键表编号的标签、塞在里面的 ID3,这里不认,交给整个读下来再解析的那条路。
                    sawEverything = false
                default:
                    break
                }
            }
            return nil
        }

        var walk = ISOBaseMediaTopLevelBoxWalk(head: head, fileSize: fileSize, maximumMoovByteCount: .max)
        while case .needsHeader(let offset, let count) = walk.step {
            let header = try await bytes(at: offset, count: count, readsAhead: true)
            walk.consume(header: header)
        }
        guard case .foundMoov(let offset, let size) = walk.step else { return .incomplete }
        // 长度写成 0 或 1 的 moov 头长不一样,再认一次盒头。
        let header = try await bytes(at: offset, count: Int(min(16, size)), readsAhead: true)
        guard case .box(let movie) = ISOBaseMediaTopLevelBoxWalk.parseHeader(
            header, remaining: size, isFirstBox: false
        ) else { return .incomplete }
        if let found = try await picture(in: "moov", (offset + Int64(movie.headerSize))..<(offset + size)) {
            return .found(found)
        }
        return sawEverything ? .absent : .incomplete
    }

    /// `data` 是文件里从 `origin` 开始的一段;取其中从 `offset` 起、至多 `count` 字节,不在里面就是 nil。
    private static func slice(of data: Data, startingAt origin: Int64, from offset: Int64, count: Int) -> Data? {
        let start = offset - origin
        guard start >= 0, start < Int64(data.count) else { return nil }
        let lower = data.startIndex + Int(start)
        return data.subdata(in: lower..<min(data.endIndex, lower + count))
    }
}
