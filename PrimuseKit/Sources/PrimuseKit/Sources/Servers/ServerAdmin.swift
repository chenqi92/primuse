import CryptoKit
import Foundation

/// 音乐服务器的「服务器管理」:各家服务器(Navidrome、Jellyfin、Emby)的用户与媒体库,
/// 换成同一套数据给界面用。只有管理员账号能用。
public enum ServerAdmin {
    public struct Access: Equatable, Sendable {
        public let userID: String
        public let username: String
        public let isAdmin: Bool
        /// 这家服务器有没有「显示名称」「邮箱」这两项(Jellyfin、Emby 只有用户名)。
        public let editsDisplayName: Bool
        public let editsEmail: Bool

        public init(userID: String, username: String, isAdmin: Bool, editsDisplayName: Bool, editsEmail: Bool) {
            self.userID = userID
            self.username = username
            self.isAdmin = isAdmin
            self.editsDisplayName = editsDisplayName
            self.editsEmail = editsEmail
        }
    }

    public struct Library: Equatable, Sendable, Identifiable, Hashable {
        public let id: String
        public let name: String
        public let songCount: Int?

        public init(id: String, name: String, songCount: Int? = nil) {
            self.id = id
            self.name = name
            self.songCount = songCount
        }
    }

    public struct User: Equatable, Sendable, Identifiable {
        public let id: String
        public let userName: String
        public let displayName: String?
        public let email: String?
        public let isAdmin: Bool
        public let isDisabled: Bool
        public let lastSeenAt: Date?
        /// 能看到的媒体库;nil 表示全部(或这台服务器不分库)。
        public let libraryIDs: [String]?

        public init(
            id: String, userName: String, displayName: String? = nil, email: String? = nil,
            isAdmin: Bool, isDisabled: Bool = false, lastSeenAt: Date? = nil, libraryIDs: [String]? = nil
        ) {
            self.id = id
            self.userName = userName
            self.displayName = displayName
            self.email = email
            self.isAdmin = isAdmin
            self.isDisabled = isDisabled
            self.lastSeenAt = lastSeenAt
            self.libraryIDs = libraryIDs
        }
    }

    /// 新建或修改。`password` 为 nil 时不改密码;`libraryIDs` 为 nil 时不动库权限。
    public struct Draft: Equatable, Sendable {
        public var userName: String
        public var displayName: String
        public var email: String
        public var password: String?
        public var isAdmin: Bool
        public var libraryIDs: [String]?

        public init(
            userName: String, displayName: String = "", email: String = "",
            password: String? = nil, isAdmin: Bool = false, libraryIDs: [String]? = nil
        ) {
            self.userName = userName
            self.displayName = displayName
            self.email = email
            self.password = password
            self.isAdmin = isAdmin
            self.libraryIDs = libraryIDs
        }
    }

    public enum Failure: Error, Equatable, Sendable {
        case unavailable
        case notAdmin
        case authenticationFailed
        case accountMismatch
        case invalidResponse
        case duplicateName
        case rejected(String?)
    }
}

/// Jellyfin、Emby 的 `/Users` 一套接口:解析返回、拼请求体。两家的数据长得一样(Emby 是 Jellyfin 的前身)。
public enum MediaServerUserAdminPayloads {
    public static func users(from data: Data) throws -> [ServerAdmin.User] {
        guard let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw ServerAdmin.Failure.invalidResponse
        }
        return array.compactMap(user)
    }

    public static func user(_ json: [String: Any]) -> ServerAdmin.User? {
        guard let id = json["Id"] as? String, !id.isEmpty, let name = json["Name"] as? String else { return nil }
        let policy = json["Policy"] as? [String: Any] ?? [:]
        let allFolders = policy["EnableAllFolders"] as? Bool ?? true
        return ServerAdmin.User(
            id: id,
            userName: name,
            isAdmin: policy["IsAdministrator"] as? Bool ?? false,
            isDisabled: policy["IsDisabled"] as? Bool ?? false,
            lastSeenAt: date(json["LastActivityDate"]) ?? date(json["LastLoginDate"]),
            libraryIDs: allFolders ? nil : (policy["EnabledFolders"] as? [String] ?? [])
        )
    }

    /// 当前登录的这个账号是不是管理员(`GET /Users/{id}` 的返回)。
    public static func isAdministrator(userData: Data) throws -> Bool {
        guard let json = try? JSONSerialization.jsonObject(with: userData) as? [String: Any],
              let policy = json["Policy"] as? [String: Any] else {
            throw ServerAdmin.Failure.invalidResponse
        }
        return policy["IsAdministrator"] as? Bool ?? false
    }

    /// `GET /Library/MediaFolders` 的返回:`{"Items":[{"Id":…,"Name":…}]}`。
    public static func libraries(from data: Data) throws -> [ServerAdmin.Library] {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = json["Items"] as? [[String: Any]] else {
            throw ServerAdmin.Failure.invalidResponse
        }
        return items.compactMap { item in
            guard let id = item["Id"] as? String, let name = item["Name"] as? String else { return nil }
            return ServerAdmin.Library(id: id, name: name)
        }
    }

    /// 改权限要把整份策略原样发回去,只换这几项;别的字段(下载、转码、登录方式…)不动,否则会被清掉。
    /// `userData` 是 `GET /Users/{id}` 的返回。
    public static func policyUpdate(userData: Data, isAdmin: Bool, libraryIDs: [String]?) throws -> Data {
        guard let json = try? JSONSerialization.jsonObject(with: userData) as? [String: Any],
              var policy = json["Policy"] as? [String: Any] else {
            throw ServerAdmin.Failure.invalidResponse
        }
        policy["IsAdministrator"] = isAdmin
        if isAdmin {
            policy["EnableAllFolders"] = true
        } else if let libraryIDs {
            policy["EnableAllFolders"] = false
            policy["EnabledFolders"] = libraryIDs
        }
        return try JSONSerialization.data(withJSONObject: policy)
    }

    public static func newUserBody(name: String, password: String) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["Name": name, "Password": password])
    }

    /// 管理员给别人设密码不用旧密码。Emby 还要带上 `Id`。
    public static func passwordBody(userID: String, newPassword: String) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "Id": userID, "NewPw": newPassword, "ResetPassword": false,
        ])
    }

    /// 服务器拒绝时给的原因;Jellyfin 重名是 `A user with the name 'x' already exists.`。
    public static func failure(status: Int, body: Data) -> ServerAdmin.Failure {
        let text = String(data: body, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        switch status {
        case 401: return .authenticationFailed
        case 403: return .notAdmin
        case 404, 405, 501: return .unavailable
        default:
            if let text, text.localizedCaseInsensitiveContains("already exists") { return .duplicateName }
            return .rejected(text?.isEmpty == false ? String(text!.prefix(300)) : nil)
        }
    }

    /// .NET 的时间带七位小数:`2026-11-18T09:12:03.1234567Z`。截到毫秒再解析。
    static func date(_ value: Any?) -> Date? {
        guard var text = value as? String, !text.isEmpty, !text.hasPrefix("0001-01-01") else { return nil }
        if let dot = text.firstIndex(of: "."),
           let zone = text[dot...].firstIndex(where: { $0 == "Z" || $0 == "+" || $0 == "-" }) {
            let fraction = text[text.index(after: dot)..<zone]
            text.replaceSubrange(dot..<zone, with: "." + fraction.prefix(3).padding(toLength: 3, withPad: "0", startingAt: 0))
        }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = text.contains(".") ? [.withInternetDateTime, .withFractionalSeconds] : [.withInternetDateTime]
        return formatter.date(from: text)
    }
}

// MARK: - Subsonic 同服务器正在收听(`getNowPlaying`)

public struct ServerNowPlayingEntry: Identifiable, Equatable, Sendable {
    public let id: String
    public let username: String
    public let playerName: String?
    public let minutesAgo: Int
    public let songID: String?
    public let serverPath: String?
    public let title: String
    public let artist: String?
    public let album: String?
    public let duration: TimeInterval?
    public let suffix: String?
    public let bitRate: Int?

    public init(
        id: String,
        username: String,
        playerName: String? = nil,
        minutesAgo: Int = 0,
        songID: String? = nil,
        serverPath: String? = nil,
        title: String,
        artist: String? = nil,
        album: String? = nil,
        duration: TimeInterval? = nil,
        suffix: String? = nil,
        bitRate: Int? = nil
    ) {
        self.id = id
        self.username = username
        self.playerName = playerName
        self.minutesAgo = max(0, minutesAgo)
        self.songID = songID
        self.serverPath = serverPath
        self.title = title
        self.artist = artist
        self.album = album
        self.duration = duration
        self.suffix = suffix
        self.bitRate = bitRate
    }

    public var subtitleText: String? {
        let parts = [artist, album].compactMap { value -> String? in
            guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
                return nil
            }
            return trimmed
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    public var formatBadgeText: String? {
        var parts: [String] = []
        if let suffix, !suffix.isEmpty {
            parts.append(suffix.uppercased())
        }
        if let bitRate, bitRate > 0 {
            parts.append("\(bitRate) kbps")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

public enum ServerNowPlayingParser {
    private static let fallbackExtensions = [
        "flac", "mp3", "m4a", "opus", "ogg", "wav", "aac", "alac", "ape", "wv", "aiff", "dsf", "dff", "wma",
    ]

    public static func parse(data: Data) throws -> [ServerNowPlayingEntry] {
        let normalizedData = (try? SubsonicResponseCompatibility.normalizedJSONData(data)) ?? data
        guard let root = try? JSONSerialization.jsonObject(with: normalizedData) as? [String: Any],
              let response = root["subsonic-response"] as? [String: Any] else {
            throw ServerAdmin.Failure.invalidResponse
        }
        if let status = response["status"] as? String, status.lowercased() == "failed" {
            let errorDict = response["error"] as? [String: Any]
            let code = intValue(errorDict?["code"])
            let message = trimmedString(errorDict?["message"])
            switch code {
            case 40, 41: throw ServerAdmin.Failure.authenticationFailed
            case 50: throw ServerAdmin.Failure.notAdmin
            default: throw ServerAdmin.Failure.rejected(message)
            }
        }
        let rawEntries = try extractRawEntries(from: response["nowPlaying"])
        guard !rawEntries.isEmpty else { return [] }

        var countsByBaseID: [String: Int] = [:]
        var indexed: [(offset: Int, entry: ServerNowPlayingEntry)] = []
        indexed.reserveCapacity(rawEntries.count)

        for (offset, raw) in rawEntries.enumerated() {
            guard let username = trimmedString(raw["username"]) else { continue }
            let serverPath = trimmedString(raw["path"])
            let fallbackTitle = serverPath.flatMap { path -> String? in
                let stem = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
                return stem.isEmpty ? nil : stem
            }
            guard let title = trimmedString(raw["title"]) ?? fallbackTitle else { continue }
            let playerName = trimmedString(raw["playerName"])
            let playerID = trimmedString(raw["playerId"])
            let minutesAgo = max(0, intValue(raw["minutesAgo"]) ?? 0)
            let songID = trimmedString(raw["id"])
            let artist = cleanedMetadata(raw["displayArtist"], placeholder: "[Unknown Artist]")
                ?? cleanedMetadata(raw["artist"], placeholder: "[Unknown Artist]")
            let album = cleanedMetadata(raw["album"], placeholder: "[Unknown Album]")
            let durationValue = doubleValue(raw["duration"])
            let duration = (durationValue != nil && durationValue! > 0 && durationValue!.isFinite) ? durationValue : nil
            let suffix = trimmedString(raw["suffix"])?.lowercased()
            let bitRateValue = intValue(raw["bitRate"])
            let bitRate = (bitRateValue != nil && bitRateValue! > 0) ? bitRateValue : nil

            let baseID = "\(username)|\(playerID ?? playerName ?? "")|\(songID ?? serverPath ?? title)|\(minutesAgo)"
            let seenCount = (countsByBaseID[baseID] ?? 0) + 1
            countsByBaseID[baseID] = seenCount
            let uniqueID = seenCount == 1 ? baseID : "\(baseID)#\(seenCount)"

            indexed.append((
                offset: offset,
                entry: ServerNowPlayingEntry(
                    id: uniqueID,
                    username: username,
                    playerName: playerName,
                    minutesAgo: minutesAgo,
                    songID: songID,
                    serverPath: serverPath,
                    title: title,
                    artist: artist,
                    album: album,
                    duration: duration,
                    suffix: suffix,
                    bitRate: bitRate
                )
            ))
        }

        indexed.sort { lhs, rhs in
            if lhs.entry.minutesAgo != rhs.entry.minutesAgo {
                return lhs.entry.minutesAgo < rhs.entry.minutesAgo
            }
            return lhs.offset < rhs.offset
        }
        return indexed.map(\.entry)
    }

    /// 按 SubsonicSource 入库规则生成候选相对路径 `/songs/<songID>.<ext>`。
    public static func candidateRelativePaths(for entry: ServerNowPlayingEntry) -> [String] {
        guard let songID = entry.songID?.trimmingCharacters(in: .whitespacesAndNewlines), !songID.isEmpty else {
            return []
        }
        var extensions: [String] = []
        func appendExtension(_ raw: String?) {
            guard let ext = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  !ext.isEmpty, !extensions.contains(ext) else { return }
            extensions.append(ext)
        }
        appendExtension(entry.suffix)
        if let serverPath = entry.serverPath {
            appendExtension((serverPath as NSString).pathExtension)
        }
        for ext in fallbackExtensions { appendExtension(ext) }
        return extensions.map { "/songs/\(songID).\($0)" }
    }

    /// 按 `SubsonicSource` 的 `SHA256("\(sourceID):\(relativePath)").prefix(16)` 计算精确候选曲目 ID。
    public static func candidateSongIDs(for entry: ServerNowPlayingEntry, sourceID: String) -> [String] {
        candidateRelativePaths(for: entry).map { relativePath in
            SHA256.hash(data: Data("\(sourceID):\(relativePath)".utf8))
                .prefix(16)
                .map { String(format: "%02x", $0) }
                .joined()
        }
    }

    /// 在有界候选曲目中挑选最匹配的一首（优先服务端路径，其次歌名+歌手+专辑、歌名+歌手、歌名）。
    public static func bestCatalogMatch(for entry: ServerNowPlayingEntry, in songs: [Song]) -> Song? {
        guard !songs.isEmpty else { return nil }
        if let serverPath = normalizedPath(entry.serverPath) {
            if let exactPath = songs.first(where: {
                normalizedPath($0.serverFilePath) == serverPath || normalizedPath($0.filePath) == serverPath
            }) {
                return exactPath
            }
        }
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]
        func equals(_ lhs: String?, _ rhs: String?) -> Bool {
            guard let l = lhs?.trimmingCharacters(in: .whitespacesAndNewlines), !l.isEmpty,
                  let r = rhs?.trimmingCharacters(in: .whitespacesAndNewlines), !r.isEmpty else { return false }
            return l.compare(r, options: options) == .orderedSame
        }
        if let artist = entry.artist, let album = entry.album,
           let match = songs.first(where: {
               equals($0.title, entry.title)
                   && (equals($0.artistName, artist) || equals($0.albumArtistName, artist))
                   && equals($0.albumTitle, album)
           }) {
            return match
        }
        if let artist = entry.artist,
           let match = songs.first(where: {
               equals($0.title, entry.title)
                   && (equals($0.artistName, artist) || equals($0.albumArtistName, artist))
           }) {
            return match
        }
        return songs.first { equals($0.title, entry.title) }
    }

    /// 在指定源的 `LibraryCatalog` 中按服务器 ID 哈希、精确路径、有界标题/艺人检索对应入库曲目（不物化整库数组）。
    public static func resolveCatalogSong(
        for entry: ServerNowPlayingEntry,
        sourceID: String,
        in catalog: LibraryCatalog
    ) throws -> Song? {
        let scope = LibrarySongScope.source(sourceID)
        let candidateIDs = candidateSongIDs(for: entry, sourceID: sourceID)
        if !candidateIDs.isEmpty, let hit = try catalog.songs(ids: candidateIDs, scope: scope).first {
            return hit
        }
        var paths = candidateRelativePaths(for: entry)
        if let serverPath = entry.serverPath, !serverPath.isEmpty {
            paths.append(serverPath)
            if !serverPath.hasPrefix("/") { paths.append("/" + serverPath) }
        }
        for path in paths {
            if let id = try catalog.songID(sourceID: sourceID, filePath: path),
               let hit = try catalog.songs(ids: [id], scope: scope).first {
                return hit
            }
        }
        let sourceRows = try catalog.rowList(scope)
        guard !sourceRows.rowids.isEmpty else { return nil }
        let rawQueries = [[entry.title, entry.artist].compactMap { $0 }.joined(separator: " "), entry.title]
        for raw in rawQueries {
            guard let query = LibraryFindPolicy.query(raw) else { continue }
            let matched = try catalog.songRowList(sourceRows, matching: query)
            guard !matched.rowids.isEmpty else { continue }
            let topSongs = try catalog.songs(rowids: matched.rowids.prefix(20))
            if let best = bestCatalogMatch(for: entry, in: topSongs) { return best }
        }
        return nil
    }

    private static func extractRawEntries(from nowPlaying: Any?) throws -> [[String: Any]] {
        guard let nowPlaying, !(nowPlaying is NSNull) else { return [] }
        if let text = nowPlaying as? String {
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return [] }
            throw ServerAdmin.Failure.invalidResponse
        }
        if let array = nowPlaying as? [[String: Any]] { return array }
        guard let dict = nowPlaying as? [String: Any] else {
            throw ServerAdmin.Failure.invalidResponse
        }
        guard let entry = dict["entry"], !(entry is NSNull) else { return [] }
        if let array = entry as? [[String: Any]] { return array }
        if let single = entry as? [String: Any] { return [single] }
        if let text = entry as? String, text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return [] }
        throw ServerAdmin.Failure.invalidResponse
    }

    private static func trimmedString(_ value: Any?) -> String? {
        if let text = value as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            let text = number.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : text
        }
        return nil
    }

    private static func cleanedMetadata(_ value: Any?, placeholder: String) -> String? {
        guard let text = trimmedString(value), text.caseInsensitiveCompare(placeholder) != .orderedSame else {
            return nil
        }
        return text
    }

    private static func intValue(_ value: Any?) -> Int? {
        if let int = value as? Int { return int }
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            return number.intValue
        }
        if let text = value as? String {
            return Int(text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return nil
    }

    private static func doubleValue(_ value: Any?) -> Double? {
        if let double = value as? Double { return double }
        if let int = value as? Int { return Double(int) }
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            return number.doubleValue
        }
        if let text = value as? String {
            return Double(text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return nil
    }

    private static func normalizedPath(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: CharacterSet(charactersIn: "/ \t\n\r")),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }
}
