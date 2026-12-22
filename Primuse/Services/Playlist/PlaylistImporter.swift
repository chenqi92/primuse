import Foundation
import PrimuseKit

/// 解析 m3u8 / Primuse-JSON 文件, 跟当前 library 匹配, 给 UI 一个
/// preview 让用户确认再创建歌单。
///
/// 匹配优先级 (高到低):
/// 1. JSON 里 song.id 完全匹配 (同一个 Primuse 实例间)
/// 2. 文件路径 basename 完全匹配 (跨机/跨平台 NAS 路径不一致也能命中)
/// 3. (title, artist) 模糊匹配 (去 diacritic / 大小写 / trim)
/// 4. 多个匹配命中: 用 DuplicateDetector 质量评分挑最高音质
@MainActor
enum PlaylistImporter {
    /// 单条 import 解析结果。`matchedSong` 为 nil 表示库里没找到。
    struct ImportEntry: Identifiable {
        let id = UUID()
        /// 原始文件里描述的曲目 (展示用)
        let displayTitle: String
        let displayArtist: String?
        /// 库里命中的歌曲, nil = 未匹配
        let matchedSong: Song?
        /// 命中的方式 — 让用户大概知道怎么对上的
        let matchKind: MatchKind?
        /// 没对上、但规则够得上「可能是」的歌, 给用户一键确认。
        var suggestedSong: Song? = nil
        /// 没对上时要保留成置灰占位所用的元数据(来源、专辑、时长…)。
        var pendingTemplate: PlaylistPendingEntry? = nil

        init(
            displayTitle: String,
            displayArtist: String?,
            matchedSong: Song?,
            matchKind: MatchKind?,
            suggestedSong: Song? = nil,
            pendingTemplate: PlaylistPendingEntry? = nil
        ) {
            self.displayTitle = displayTitle
            self.displayArtist = displayArtist
            self.matchedSong = matchedSong
            self.matchKind = matchKind
            self.suggestedSong = suggestedSong
            self.pendingTemplate = pendingTemplate
        }

        /// 置灰保留时写进歌单的占位。
        var pendingEntry: PlaylistPendingEntry? {
            if let pendingTemplate { return pendingTemplate }
            let title = displayTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { return nil }
            let artists = (displayArtist ?? "")
                .components(separatedBy: " / ")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            return PlaylistPendingEntry(title: title, artists: artists, origin: "file")
        }

        enum MatchKind: String {
            case songID    // Primuse-JSON 完整匹配
            case basename  // m3u8 文件名匹配
            case fuzzy     // 标题+艺术家模糊
        }
    }

    struct ImportPreview {
        let suggestedName: String
        let entries: [ImportEntry]
        /// 每改一次匹配都会生成一份新的预览; 合并预估按它重算。
        let revision = UUID()

        var matchedCount: Int { entries.filter { $0.matchedSong != nil }.count }
        var missingCount: Int { entries.filter { $0.matchedSong == nil }.count }
        /// 没对上的里面有「可能是」候选的条数。
        var probableCount: Int { entries.filter { $0.matchedSong == nil && $0.suggestedSong != nil }.count }
    }

    enum ImportError: LocalizedError {
        case unsupportedFormat
        case malformed(String)
        case empty

        var errorDescription: String? {
            switch self {
            case .unsupportedFormat: return String(localized: "playlist_import_err_format")
            case .malformed(let why): return String(format: String(localized: "playlist_import_err_malformed_format"), why)
            case .empty: return String(localized: "playlist_import_err_empty")
            }
        }
    }

    /// 入口 —— 自动按扩展名分流。
    static func parseAndMatch(fileURL: URL, library: MusicLibrary) throws -> ImportPreview {
        let ext = fileURL.pathExtension.lowercased()
        // SecurityScopedResource: Files document picker 给的 URL 受沙箱保护,
        // 必须 startAccessing 才能读, 否则 Data(contentsOf:) 报权限错。
        let scoped = fileURL.startAccessingSecurityScopedResource()
        defer { if scoped { fileURL.stopAccessingSecurityScopedResource() } }

        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch {
            throw ImportError.malformed(error.localizedDescription)
        }

        let detected = MediaImportText.decode(data).map { MediaImportText.fileExtension(for: $0, suggested: ext) } ?? ext
        switch detected {
        case "m3u", "m3u8":
            return try parseM3U8(data: data, fileName: fileURL.deletingPathExtension().lastPathComponent, library: library)
        case "json":
            return try parseJSON(data: data, fileName: fileURL.deletingPathExtension().lastPathComponent, library: library)
        default:
            throw ImportError.unsupportedFormat
        }
    }

    // MARK: - JSON parser

    private static func parseJSON(data: Data, fileName: String, library: MusicLibrary) throws -> ImportPreview {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let file: PlaylistExporter.PrimusePlaylistFile
        do {
            file = try decoder.decode(PlaylistExporter.PrimusePlaylistFile.self, from: MediaImportText.decode(data).map { Data($0.utf8) } ?? data)
        } catch {
            throw ImportError.malformed(error.localizedDescription)
        }
        guard !file.tracks.isEmpty else { throw ImportError.empty }

        var wantedBasenames = Set<String>()
        var wantedTitles = Set<String>()
        for track in file.tracks where library.unobservedVisibleSong(id: track.songID) == nil {
            wantedBasenames.formUnion(basenameCandidates(for: track.filePath))
            let normalized = normalize(track.title)
            if !normalized.isEmpty { wantedTitles.insert(normalized) }
        }
        let index = SongMatchIndex(library: library, basenames: wantedBasenames, titles: wantedTitles)
        let entries = file.tracks.map { track -> ImportEntry in
            // 1. song.id 完全匹配
            if let s = library.unobservedVisibleSong(id: track.songID) {
                return ImportEntry(
                    displayTitle: track.title,
                    displayArtist: track.artistName,
                    matchedSong: s,
                    matchKind: .songID
                )
            }
            // 2. basename 匹配
            if let s = index.matchByBasename(track.filePath, title: track.title, artist: track.artistName) {
                return ImportEntry(
                    displayTitle: track.title,
                    displayArtist: track.artistName,
                    matchedSong: s,
                    matchKind: .basename
                )
            }
            // 3. 模糊匹配 title+artist
            if let s = index.matchByTitleArtist(title: track.title, artist: track.artistName) {
                return ImportEntry(
                    displayTitle: track.title,
                    displayArtist: track.artistName,
                    matchedSong: s,
                    matchKind: .fuzzy
                )
            }
            return ImportEntry(
                displayTitle: track.title,
                displayArtist: track.artistName,
                matchedSong: nil,
                matchKind: nil,
                pendingTemplate: filePlaceholder(track.title, track.artistName, duration: track.durationSec.map(Double.init), songID: track.songID)
            )
        }
        return ImportPreview(suggestedName: file.playlist.name, entries: entries)
    }

    nonisolated static func filePlaceholder(
        _ title: String, _ artist: String?, duration: Double?, songID: String? = nil
    ) -> PlaylistPendingEntry {
        PlaylistPendingEntry(title: title, artists: artist?.components(separatedBy: " / ") ?? [],
                             duration: duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil },
                             origin: "file", formerSongID: songID)
    }

    nonisolated static func extInfDuration(_ info: String?) -> Double? {
        guard let info, let comma = info.firstIndex(of: ",") else { return nil }
        return Double(info[..<comma].trimmingCharacters(in: .whitespaces))
    }

    // MARK: - m3u8 parser

    /// EXTM3U 解析 — 标准格式:
    /// ```
    /// #EXTM3U
    /// #PLAYLIST:歌单名         (可选)
    /// #EXTINF:时长,艺术家 - 歌名  (可选, 跟在文件路径前)
    /// 文件路径
    /// ```
    /// `#EXTINF` 不存在时 fallback 到从路径推断 displayTitle。
    private static func parseM3U8(data: Data, fileName: String, library: MusicLibrary) throws -> ImportPreview {
        guard let text = MediaImportText.decode(data) else {
            throw ImportError.malformed("encoding")
        }
        var playlistName = fileName
        var pendingExtInf: String?
        var rawEntries: [(path: String, extInf: String?)] = []

        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = MediaImportText.cleaned(String(rawLine))
            if line.isEmpty { continue }
            if line.lowercased().hasPrefix("#extm3u") { continue }
            if line.lowercased().hasPrefix("#playlist:") {
                playlistName = String(line.dropFirst("#PLAYLIST:".count)).trimmingCharacters(in: .whitespaces)
                if playlistName.isEmpty { playlistName = fileName }
                continue
            }
            if line.lowercased().hasPrefix("#extinf:") {
                pendingExtInf = String(line.dropFirst("#EXTINF:".count))
                continue
            }
            if line.hasPrefix("#") { continue }  // 其他注释跳过
            rawEntries.append((path: line, extInf: pendingExtInf))
            pendingExtInf = nil
        }
        guard !rawEntries.isEmpty else { throw ImportError.empty }

        let parsedRows = rawEntries.map { raw -> (path: String, title: String, artist: String?, duration: Double?) in
            let (displayTitle, displayArtist) = parseExtInf(raw.extInf, fallbackPath: raw.path)
            return (raw.path, displayTitle, displayArtist, extInfDuration(raw.extInf))
        }
        var wantedBasenames = Set<String>()
        var wantedTitles = Set<String>()
        for row in parsedRows {
            wantedBasenames.formUnion(basenameCandidates(for: row.path))
            let normalized = normalize(row.title)
            if !normalized.isEmpty { wantedTitles.insert(normalized) }
        }
        let index = SongMatchIndex(library: library, basenames: wantedBasenames, titles: wantedTitles)
        let entries = parsedRows.map { row -> ImportEntry in
            let displayTitle = row.title
            let displayArtist = row.artist
            // 1. basename 匹配
            if let s = index.matchByBasename(row.path, title: displayTitle, artist: displayArtist) {
                return ImportEntry(
                    displayTitle: displayTitle,
                    displayArtist: displayArtist,
                    matchedSong: s,
                    matchKind: .basename
                )
            }
            // 2. 模糊匹配
            if let s = index.matchByTitleArtist(title: displayTitle, artist: displayArtist) {
                return ImportEntry(
                    displayTitle: displayTitle,
                    displayArtist: displayArtist,
                    matchedSong: s,
                    matchKind: .fuzzy
                )
            }
            return ImportEntry(
                displayTitle: displayTitle,
                displayArtist: displayArtist,
                matchedSong: nil,
                matchKind: nil,
                pendingTemplate: filePlaceholder(displayTitle, displayArtist, duration: row.duration)
            )
        }
        return ImportPreview(suggestedName: playlistName, entries: entries)
    }

    /// 解析 `#EXTINF:duration,Artist - Title` 格式。Artist 段可能没有 (用户
    /// 自己手写的 m3u8 常见), 这种情况整段当 title。
    private static func parseExtInf(_ extInf: String?, fallbackPath: String) -> (title: String, artist: String?) {
        MediaImportText.playlistTrackTitle(extInfo: extInf, path: fallbackPath)
    }

    // MARK: - Match strategies

    /// Pre-index once so importing M tracks into an N-song library is O(N+M)
    /// instead of repeatedly filtering and normalizing the whole library.
    private struct SongMatchIndex {
        private let byBasename: [String: [Song]]
        private let byNormalizedTitle: [String: [Song]]

        @MainActor init(library: MusicLibrary, basenames wantedBasenames: Set<String>, titles wantedTitles: Set<String>) {
            guard !wantedBasenames.isEmpty || !wantedTitles.isEmpty,
                  let catalog = library.authoritativeCatalogLookup?.catalog
                    ?? library.lookupOutsideTheModel?.catalog
                    ?? library.catalogHost?.mirror.caughtUpCatalog else {
                byBasename = [:]
                byNormalizedTitle = [:]
                return
            }
            var basenames: [String: [Song]] = [:]
            var titles: [String: [Song]] = [:]
            try? catalog.forEachSong(.visible) { _, song in
                let basename = (song.filePath.replacingOccurrences(of: "\\", with: "/") as NSString).lastPathComponent.lowercased()
                if wantedBasenames.contains(basename) {
                    basenames[basename, default: []].append(song)
                }
                let title = PlaylistImporter.normalize(song.title)
                if !title.isEmpty, wantedTitles.contains(title) {
                    titles[title, default: []].append(song)
                }
                return true
            }
            byBasename = basenames
            byNormalizedTitle = titles
        }

        func matchByBasename(_ path: String, title: String, artist: String?) -> Song? {
            for needle in PlaylistImporter.basenameCandidates(for: path) {
                if let match = PlaylistImporter.chooseBest(from: (byBasename[needle] ?? []).filter {
                    PlaylistEntryMatcher.fileMetadataMatches($0, title: title, artist: artist)
                }) {
                    return match
                }
            }
            return nil
        }

        func matchByTitleArtist(title: String, artist: String?) -> Song? {
            let normalizedTitle = PlaylistImporter.normalize(title)
            guard !normalizedTitle.isEmpty,
                  let candidates = byNormalizedTitle[normalizedTitle]
            else { return nil }
            guard let artist else {
                return nil
            }
            let normalizedArtist = PlaylistImporter.normalize(artist)
            return PlaylistImporter.chooseBest(from: candidates.filter {
                PlaylistImporter.normalize($0.artistName ?? "") == normalizedArtist
            })
        }
    }

    nonisolated private static func chooseBest(from songs: [Song]) -> Song? {
        songs.count == 1 ? songs.first : nil
    }

    nonisolated private static func normalize(_ s: String) -> String {
        s.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
    }

    nonisolated private static func basenameCandidates(for rawPath: String) -> [String] {
        MediaImportText.fileBasenames(rawPath)
    }

    // MARK: - Apply

    /// 按预览顺序创建歌单。
    /// `keepingMissing` 为真时, 没对上的条目以置灰占位按原位置写进去, 以后曲库里
    /// 有了会自动点亮。
    @discardableResult
    static func createPlaylist(
        from preview: ImportPreview,
        named playlistName: String,
        keepingMissing: Bool = true,
        library: MusicLibrary
    ) -> Playlist {
        guard keepingMissing else {
            let songIDs = preview.entries.compactMap { $0.matchedSong?.id }
            // 按导入顺序一次写入。逐首 add 会让大型歌单重复持久化整份曲库
            // 快照并向 SwiftUI / CloudKit 发布 N 次。
            return library.createPlaylist(name: playlistName, songIDs: songIDs)
        }
        return library.createPlaylist(name: playlistName, members: members(of: preview, keepingMissing: true))
    }

    /// 合并进已有歌单(#174)。已经有的歌不会重复, 原有的歌和顺序不动。
    static func mergePlaylist(
        from preview: ImportPreview,
        into playlistID: String,
        keepingMissing: Bool,
        library: MusicLibrary
    ) {
        library.mergeImportedPlaylist(members(of: preview, keepingMissing: keepingMissing), intoPlaylist: playlistID)
    }

    /// 按导入顺序排好的成员: 对上的歌, 以及(`keepingMissing` 时)没对上的置灰占位。
    static func members(of preview: ImportPreview, keepingMissing: Bool) -> [MusicLibrary.PlaylistImportMember] {
        preview.entries.compactMap { entry -> MusicLibrary.PlaylistImportMember? in
            if let song = entry.matchedSong { return .song(song.id, importKey: entry.pendingTemplate?.importKey) }
            guard keepingMissing else { return nil }
            return entry.pendingEntry.map { .pending($0) }
        }
    }

    /// 批量导入里的一份: 按去向转成曲库的写入。名字、目标或内容不满足条件时返回 nil。
    static func write(
        from preview: ImportPreview,
        destination: PlaylistImportDestination,
        named playlistName: String,
        mergeTargetID: String?,
        keepingMissing: Bool
    ) -> MusicLibrary.PlaylistImportWrite? {
        switch destination {
        case .likedSongs:
            let members = members(of: preview, keepingMissing: keepingMissing)
            return members.isEmpty ? nil : .likedSongs(members: members)
        case .existingPlaylist:
            guard let mergeTargetID else { return nil }
            return .merge(members: members(of: preview, keepingMissing: keepingMissing), playlistID: mergeTargetID)
        case .newPlaylist:
            let name = playlistName.trimmingCharacters(in: .whitespacesAndNewlines)
            let members = members(of: preview, keepingMissing: keepingMissing)
            guard !name.isEmpty, !members.isEmpty else { return nil }
            return .newPlaylist(name: name, members: members)
        }
    }

    static func addToLikedSongs(from preview: ImportPreview, keepingMissing: Bool = true, library: MusicLibrary) {
        library.importLikedMembers(members(of: preview, keepingMissing: keepingMissing))
    }

    /// 「我喜欢」在应用各语言下的名字。标记字段出现之前导出的文件只能靠歌单名
    /// 认出来, 而导出时的系统语言不一定是现在这一种。
    static func likedPlaylistNamesInEveryLanguage() -> [String] {
        let key = "playlist_liked_name"
        var names = [String(localized: "playlist_liked_name")]
        for localization in Bundle.main.localizations {
            guard let path = Bundle.main.path(forResource: localization, ofType: "lproj"),
                  let bundle = Bundle(path: path) else { continue }
            let name = bundle.localizedString(forKey: key, value: nil, table: nil)
            if name != key { names.append(name) }
        }
        return names
    }
}
