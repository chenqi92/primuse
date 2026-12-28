import CryptoKit
import Foundation

/// Ting Reader 的地址与引用约定。
///
/// 一章就是服务器上的一个音频文件,在 Primuse 里是一首歌。歌曲路径是不含服务器文件路径的合成引用
/// (`/tingreader/books/{bookID}/chapters/{chapterID}.{ext}`),播放时回到 `/api/stream/{chapterID}`
/// 并附 Bearer token;上报进度要书 id,所以它也在路径里。
public enum TingReaderAPIProtocol {
    public static let defaultPort = 3000
    public static let sourceLibraryType = "source"
    public static let rssLibraryType = "rss"
    /// 服务端在线书源插件分页拉章的页长上限(`sources.rs` 内按 `1...100` 换算页码,内外页长对齐才不漏章)。
    public static let sourceChapterPageSize = 100
    public static let maxSourceChapterPages = 500

    public static func isSourceBook(bookID: String, libraryType: String?) -> Bool {
        libraryType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == sourceLibraryType
            || bookID.hasPrefix("source-")
    }

    /// 在线书源(`source`)与 RSS 播客库(`rss`)原本指向外部源站:直连遇到上游 403、网关错误或明文 HTTP 跳转拦截时,
    /// 允许改带 `?proxy=true` 交由服务端代取;普通本地存储库(`local` / `webdav`)保持原有明文信任询问。
    public static func usesServerStreamProxyFallback(bookID: String, libraryType: String?) -> Bool {
        if isSourceBook(bookID: bookID, libraryType: libraryType) { return true }
        return libraryType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == rssLibraryType
    }

    public static func chapterPageQueryItems(offset: Int, limit: Int = sourceChapterPageSize) -> [URLQueryItem] {
        let clampedLimit = max(1, min(limit, sourceChapterPageSize))
        return [
            URLQueryItem(name: "offset", value: String(max(0, offset))),
            URLQueryItem(name: "limit", value: String(clampedLimit)),
            URLQueryItem(name: "chapter_type", value: "all"),
            URLQueryItem(name: "order", value: "asc"),
        ]
    }

    public static func serverBaseURL(
        host rawHost: String,
        port: Int?,
        useSSL: Bool,
        basePath: String? = nil
    ) -> URL? {
        let trimmed = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let defaultScheme = useSSL ? "https" : "http"
        let candidate: String
        if trimmed.contains("://") {
            candidate = trimmed
        } else if isIPv6Literal(trimmed) {
            let literal = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            candidate = "\(defaultScheme)://[\(literal)]"
        } else {
            candidate = "\(defaultScheme)://\(trimmed)"
        }

        guard var components = URLComponents(string: candidate),
              components.host?.isEmpty == false else { return nil }
        if components.scheme?.isEmpty != false { components.scheme = defaultScheme }
        if components.port == nil, let port, port > 0 { components.port = port }
        if components.path.isEmpty || components.path == "/" {
            components.path = normalizedPrefix(basePath ?? "")
        } else {
            components.path = normalizedPrefix(components.path)
        }
        components.query = nil
        components.fragment = nil
        return components.url
    }

    /// `path` 是服务器上的完整路径(`/api/books`、`/api/auth/login`),前面只加反向代理前缀。
    /// 里面的 id 段已经用 `encodedPathComponent` 转义过,所以按已转义的路径拼,不能再让
    /// `URLComponents.path` 转一遍(`%20` 会变成 `%2520`)。
    public static func endpointURL(
        serverBaseURL: URL,
        path: String,
        queryItems: [URLQueryItem] = []
    ) -> URL? {
        guard var components = URLComponents(url: serverBaseURL, resolvingAgainstBaseURL: false) else {
            return nil
        }
        let prefix = normalizedPrefix(components.percentEncodedPath)
        let endpoint = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        components.percentEncodedPath = endpoint.isEmpty ? prefix : "\(prefix)/\(endpoint)"
        components.queryItems = queryItems.isEmpty ? nil : queryItems
        components.fragment = nil
        return FormSafeQueryURLBuilder.url(from: components)
    }

    /// 一章的音频。本地与 WebDAV 存储库回原始字节并支持 Range;不转码。
    public static func streamPath(chapterID: String) -> String {
        "/api/stream/\(encodedPathComponent(chapterID))"
    }

    public static func streamQueryItems(proxy: Bool = false, download: Bool = false) -> [URLQueryItem] {
        var items: [URLQueryItem] = []
        if proxy { items.append(URLQueryItem(name: "proxy", value: "true")) }
        if download { items.append(URLQueryItem(name: "download", value: "true")) }
        return items
    }

    public static func streamURL(
        serverBaseURL: URL,
        chapterID: String,
        proxy: Bool = false,
        download: Bool = false
    ) -> URL? {
        endpointURL(
            serverBaseURL: serverBaseURL,
            path: streamPath(chapterID: chapterID),
            queryItems: streamQueryItems(proxy: proxy, download: download)
        )
    }

    struct ChapterPagePayload {
        let rawChapters: [[String: Any]]
        let total: Int?
        let offset: Int?
        let isPagedObject: Bool
    }

    static func parseChapterPage(_ payload: Any) -> ChapterPagePayload? {
        if let array = payload as? [[String: Any]] {
            return ChapterPagePayload(rawChapters: array, total: nil, offset: nil, isPagedObject: false)
        }
        guard let dictionary = payload as? [String: Any],
              let array = dictionary["chapters"] as? [[String: Any]] else {
            return nil
        }
        let total = (dictionary["total"] as? NSNumber)?.intValue
            ?? (dictionary["total"] as? String).flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        let offset = (dictionary["offset"] as? NSNumber)?.intValue
            ?? (dictionary["offset"] as? String).flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        let isPaged = offset != nil || dictionary["limit"] != nil || dictionary["chapter_type"] != nil
        return ChapterPagePayload(rawChapters: array, total: total, offset: offset, isPagedObject: isPaged)
    }

    // MARK: - Track references

    public struct TrackReference: Equatable, Sendable, Hashable {
        public let bookID: String
        public let chapterID: String
        public let fileExtension: String

        public init(bookID: String, chapterID: String, fileExtension: String) {
            self.bookID = bookID
            self.chapterID = chapterID
            self.fileExtension = fileExtension
        }
    }

    private static let trackPrefix = "/tingreader/books/"

    public static func trackPath(bookID: String, chapterID: String, fileExtension: String) -> String {
        let suffix = fileExtension.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
        return "\(trackPrefix)\(encodedPathComponent(bookID))/chapters/\(encodedPathComponent(chapterID)).\(suffix.isEmpty ? "bin" : suffix)"
    }

    public static func trackReference(from path: String) -> TrackReference? {
        guard path.hasPrefix(trackPrefix) else { return nil }
        let parts = path.dropFirst(trackPrefix.count).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[1] == "chapters" else { return nil }
        let bookID = String(parts[0]).removingPercentEncoding ?? String(parts[0])
        let leaf = String(parts[2])
        let fileExtension = (leaf as NSString).pathExtension.lowercased()
        // 服务器只认章节 id,后缀只是类型提示;按同目录规则拼出的 `<章节>.lrc` 不是这一章。
        guard !PrimuseConstants.sidecarFileExtensions.contains(fileExtension) else { return nil }
        let rawID = (leaf as NSString).deletingPathExtension
        let chapterID = rawID.removingPercentEncoding ?? rawID
        guard !bookID.isEmpty, !chapterID.isEmpty else { return nil }
        return TrackReference(bookID: bookID, chapterID: chapterID, fileExtension: fileExtension)
    }

    /// 一章在歌曲路径末段里的样子(`ServerPlaylistIdentity.serverItemID(fromFilePath:)` 读出来的就是它),
    /// 书单镜像按它把章节对回本机的歌。
    public static func serverItemID(chapterID: String) -> String {
        encodedPathComponent(chapterID)
    }

    // MARK: - Catalog entry references (book/podcast level)

    public struct CatalogEntryReference: Equatable, Sendable, Hashable {
        public let bookID: String
        public let isPodcast: Bool

        public init(bookID: String, isPodcast: Bool) {
            self.bookID = bookID
            self.isPodcast = isPodcast
        }
    }

    public static func catalogEntryPath(bookID: String, isPodcast: Bool = false) -> String {
        let leaf = isPodcast ? "podcast.mp3" : "book.mp3"
        return "\(trackPrefix)\(encodedPathComponent(bookID))/catalog/\(leaf)"
    }

    public static func catalogEntryReference(from path: String) -> CatalogEntryReference? {
        guard path.hasPrefix(trackPrefix) else { return nil }
        let parts = path.dropFirst(trackPrefix.count).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[1] == "catalog" else { return nil }
        let bookID = String(parts[0]).removingPercentEncoding ?? String(parts[0])
        let leaf = String(parts[2])
        let ext = (leaf as NSString).pathExtension.lowercased()
        guard !PrimuseConstants.sidecarFileExtensions.contains(ext) else { return nil }
        let stem = (leaf as NSString).deletingPathExtension
        guard !bookID.isEmpty, stem == "book" || stem == "podcast" else { return nil }
        return CatalogEntryReference(bookID: bookID, isPodcast: stem == "podcast")
    }

    public static func catalogEntrySongID(sourceID: String, bookID: String) -> String {
        let key = "\(sourceID):tingreader:catalog:\(bookID)"
        return SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// 从书籍代表路径或章节路径提取服务端 `bookID`。
    public static func bookID(fromPath path: String) -> String? {
        if let catalog = catalogEntryReference(from: path) { return catalog.bookID }
        return trackReference(from: path)?.bookID
    }

    /// 服务器上一章的路径(本地路径、WebDAV 路径或 RSS 里的音频地址)对应的音频后缀。
    /// `.strm` 只是一张指向别处的便条,真正的格式要播放时才知道;Primuse 自己也认 `.strm`,
    /// 留着它会被当成便条去解析,所以和认不出的后缀一样记成 `bin`。
    public static func audioFileExtension(forServerPath path: String) -> String {
        var candidate = path
        if let components = URLComponents(string: path), components.scheme != nil {
            candidate = components.path
        }
        let ext = (candidate as NSString).pathExtension.lowercased()
        guard !ext.isEmpty, ext != "strm", ext.count <= 5,
              ext.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else {
            return "bin"
        }
        return ext
    }

    // MARK: - Cover references

    /// 封面不存绝对 URL:取封面要带 token,token 会过期。服务端的封面字段可能是存储库里的
    /// 文件路径,也可能是刮削来的外链,都经 `/api/proxy/cover` 由服务器代取,所以引用里
    /// 记下书、存储库和那个原始值。
    public struct CoverReference: Equatable, Sendable {
        public let bookID: String
        public let libraryID: String
        public let path: String

        public init(bookID: String, libraryID: String, path: String) {
            self.bookID = bookID
            self.libraryID = libraryID
            self.path = path
        }
    }

    public static func coverReference(bookID: String, libraryID: String, coverPath: String) -> String {
        let encoded = Data(coverPath.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "tingreader:cover:\(encodedPathComponent(bookID)):\(encodedPathComponent(libraryID)):\(encoded)"
    }

    public static func coverReference(from reference: String) -> CoverReference? {
        let parts = reference.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 5, parts[0] == "tingreader", parts[1] == "cover", !parts[4].isEmpty else {
            return nil
        }
        let bookID = String(parts[2]).removingPercentEncoding ?? String(parts[2])
        let libraryID = String(parts[3]).removingPercentEncoding ?? String(parts[3])
        var base64 = String(parts[4])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 { base64 += "=" }
        guard !bookID.isEmpty,
              let data = Data(base64Encoded: base64),
              let path = String(data: data, encoding: .utf8),
              !path.isEmpty else { return nil }
        return CoverReference(bookID: bookID, libraryID: libraryID, path: path)
    }

    /// 服务器代取封面的查询参数,和它自带网页端的写法一致。
    public static func coverProxyQueryItems(for cover: CoverReference) -> [URLQueryItem] {
        var items = [URLQueryItem(name: "path", value: cover.path)]
        if !cover.libraryID.isEmpty { items.append(URLQueryItem(name: "library_id", value: cover.libraryID)) }
        items.append(URLQueryItem(name: "book_id", value: cover.bookID))
        return items
    }

    // MARK: - Helpers

    private static func normalizedPrefix(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        return trimmed.isEmpty ? "" : "/\(trimmed)"
    }

    private static func isIPv6Literal(_ value: String) -> Bool {
        let candidate = value.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        return candidate.contains(":") && !candidate.contains("/")
    }

    static func encodedPathComponent(_ value: String) -> String {
        let allowed = CharacterSet(
            charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
        )
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}

// MARK: - Progress, playlists and stats

/// 服务端一章的进度落到本机的样子。
public struct TingReaderChapterProgress: Sendable, Equatable {
    public let position: TimeInterval
    public let duration: TimeInterval
    public let isFinished: Bool
    public let updatedAt: Date

    public init(position: TimeInterval, duration: TimeInterval, isFinished: Bool, updatedAt: Date) {
        self.position = position
        self.duration = duration
        self.isFinished = isFinished
        self.updatedAt = updatedAt
    }
}

/// 服务端按「账号 + 书 + 章」各记一条位置,没有「听完」标记(它算书的进度时按位置占时长的比例)。
public enum TingReaderProgressPolicy {
    /// 离结尾不到本机认定听完的那段、又过了一半,就算听完 —— 和本机播放时的判断一致;
    /// 过半的条件挡住很短的章节,免得刚开头的位置被当成听完。
    public static func isFinished(position: TimeInterval, duration: TimeInterval) -> Bool {
        guard position.isFinite, duration.isFinite, duration > 0, position > 0 else { return false }
        return position >= duration - SpokenWordProgressPolicy.completionTailThreshold
            && position >= duration / 2
    }

    public static func progress(for chapter: TingReaderChapter) -> TingReaderChapterProgress? {
        guard let position = chapter.progressPosition, position.isFinite, position >= 0,
              let updatedAt = chapter.progressUpdatedAt else { return nil }
        let finished = isFinished(position: position, duration: chapter.duration)
        return TingReaderChapterProgress(
            position: finished ? chapter.duration : min(position, chapter.duration > 0 ? chapter.duration : position),
            duration: chapter.duration,
            isFinished: finished,
            updatedAt: updatedAt
        )
    }

    /// 报给服务端的位置。听完就报整章时长,这样它的书进度会算满,读回来也还是听完。
    public static func reportedPosition(position: TimeInterval, duration: TimeInterval, isFinished: Bool) -> TimeInterval {
        let safe = position.isFinite ? max(0, position) : 0
        guard duration.isFinite, duration > 0 else { return safe }
        return isFinished ? duration : min(safe, duration)
    }
}

/// 当前账号的可见收听记录。缺失记录只表示未返回，不能据此清除本机进度。
public struct TingReaderListeningProgress: Sendable, Equatable {
    public let bookID: String
    public let chapterID: String
    public let progress: TingReaderChapterProgress

    public init?(json: [String: Any]) {
        guard let bookID = trString(json["book_id"]),
              let chapterID = trString(json["chapter_id"]),
              let position = trDouble(json["position"]), position.isFinite, position >= 0,
              let updatedAt = trDate(json["updated_at"]) else { return nil }
        let duration = trDouble(json["chapter_duration"]).flatMap { $0 > 0 ? $0 : nil }
            ?? trDouble(json["duration"]) ?? 0
        guard duration.isFinite, duration >= 0 else { return nil }
        self.bookID = bookID
        self.chapterID = chapterID
        let finished = TingReaderProgressPolicy.isFinished(position: position, duration: duration)
        self.progress = TingReaderChapterProgress(
            position: finished ? duration : min(position, duration > 0 ? duration : position),
            duration: duration,
            isFinished: finished,
            updatedAt: updatedAt
        )
    }
}

/// 一份书单。服务端已经按书单顺序把书展开好了(系列会展开成系列里的书)。
public struct TingReaderPlaylist: Sendable, Equatable {
    public let id: String
    public let title: String
    public let bookIDs: [String]

    public init(id: String, title: String, bookIDs: [String]) {
        self.id = id
        self.title = title
        self.bookIDs = bookIDs
    }

    public init?(json: [String: Any]) {
        guard let id = trString(json["id"]) else { return nil }
        self.id = id
        self.title = trString(json["title"]) ?? ""
        var seen = Set<String>()
        let ids = (json["book_ids"] as? [Any])?.compactMap { trString($0) }
            ?? (json["books"] as? [[String: Any]])?.compactMap { trString($0["id"]) }
            ?? []
        self.bookIDs = ids.filter { seen.insert($0).inserted }
    }
}

/// 公开的 `/api/stats`:全服务器的书数、章节数、总时长与最近一次扫描时间。
/// 不分账号,只拿来判断服务器上的内容有没有变。
public struct TingReaderCatalogStats: Sendable, Equatable {
    public let totalBooks: Int
    public let totalChapters: Int
    public let totalDuration: Int64
    public let lastScanAt: Date?

    public init(totalBooks: Int, totalChapters: Int, totalDuration: Int64, lastScanAt: Date?) {
        self.totalBooks = totalBooks
        self.totalChapters = totalChapters
        self.totalDuration = totalDuration
        self.lastScanAt = lastScanAt
    }

    public init?(json: [String: Any]) {
        guard let books = trInt(json["total_books"]), let chapters = trInt(json["total_chapters"]) else { return nil }
        self.totalBooks = books
        self.totalChapters = chapters
        self.totalDuration = trInt64(json["total_duration"]) ?? 0
        self.lastScanAt = trDate(json["last_scan_time"])
    }

    public var contentRevision: String {
        "\(totalBooks):\(totalChapters):\(totalDuration)"
    }
}

// MARK: - JSON helpers

func trString(_ value: Any?) -> String? {
    if let string = value as? String {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
    if let number = value as? NSNumber { return number.stringValue }
    return nil
}

func trInt(_ value: Any?) -> Int? {
    if let int = value as? Int { return int }
    if let number = value as? NSNumber { return number.intValue }
    if let string = value as? String { return Int(string.trimmingCharacters(in: .whitespaces)) }
    return nil
}

func trInt64(_ value: Any?) -> Int64? {
    if let int = value as? Int64 { return int }
    if let number = value as? NSNumber { return number.int64Value }
    if let string = value as? String { return Int64(string.trimmingCharacters(in: .whitespaces)) }
    return nil
}

func trDouble(_ value: Any?) -> Double? {
    if let double = value as? Double, double.isFinite { return double }
    if let number = value as? NSNumber, number.doubleValue.isFinite { return number.doubleValue }
    if let string = value as? String, let double = Double(string.trimmingCharacters(in: .whitespaces)), double.isFinite {
        return double
    }
    return nil
}

/// 服务端的时间是 RFC 3339(进度带纳秒,`2026-10-09T12:34:56.123456789+00:00`);
/// 老数据还有 SQLite 的 `2026-10-09 12:34:56`(UTC)。小数秒截到毫秒再交给 ISO 8601 解析。
func tingReaderDate(_ text: String) -> Date? {
    var value = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard value.count >= 19 else { return nil }
    if value.count == 19, value[value.index(value.startIndex, offsetBy: 10)] == " " {
        value.replaceSubrange(value.index(value.startIndex, offsetBy: 10)...value.index(value.startIndex, offsetBy: 10), with: "T")
        value += "Z"
    }
    var hasFraction = false
    if let timeMarker = value.firstIndex(of: "T"),
       let dot = value[timeMarker...].firstIndex(of: ".") {
        let digitsStart = value.index(after: dot)
        let digitsEnd = value[digitsStart...].firstIndex { !$0.isNumber } ?? value.endIndex
        let digits = String(value[digitsStart..<digitsEnd].prefix(3))
        let millis = digits.padding(toLength: 3, withPad: "0", startingAt: 0)
        value.replaceSubrange(dot..<digitsEnd, with: ".\(millis)")
        hasFraction = true
    }
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = hasFraction ? [.withInternetDateTime, .withFractionalSeconds] : [.withInternetDateTime]
    return formatter.date(from: value)
}

func trDate(_ value: Any?) -> Date? {
    guard let text = value as? String else { return nil }
    return tingReaderDate(text)
}

/// 起播时的字节长度探测策略:
/// - 5 分钟以内且后缀属于常见有损格式的短章直接整章下载,省去服务端向上游多建一次无 Range 连接;
/// - 超过 5 分钟、时长未知、无损格式或未知后缀(`.bin` 等)先探长度走分段 Range,避开服务端 30 秒整包总超时;
/// - 探测超时或未拿到有效长度时自动回退整章下载。
public enum TingReaderPlaybackSizingPolicy {
    public static let directDownloadMaxDuration: TimeInterval = 300
    public static let probeTimeoutSeconds: TimeInterval = 4

    private static let shortDownloadLossyExtensions: Set<String> = [
        "mp3", "m4a", "m4b", "aac", "opus", "ogg",
    ]

    public static func prefersRangeSizeProbe(
        fileSize: Int64,
        duration: TimeInterval,
        filePath: String,
        fileFormat: AudioFormat
    ) -> Bool {
        if fileSize > 0 { return false }
        let suffix: String
        if let reference = TingReaderAPIProtocol.trackReference(from: filePath) {
            suffix = reference.fileExtension
        } else {
            suffix = (filePath as NSString).pathExtension.lowercased()
        }
        guard duration.isFinite, duration > 0, duration <= directDownloadMaxDuration else {
            return true
        }
        guard !fileFormat.isLossless, shortDownloadLossyExtensions.contains(suffix) else {
            return true
        }
        return false
    }
}
