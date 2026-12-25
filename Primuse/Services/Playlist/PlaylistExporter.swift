import Foundation
import PrimuseKit
#if os(macOS)
import AppKit
import UniformTypeIdentifiers
#endif

/// 把歌单序列化成可分享的文件 — 三种格式:
///
/// - **m3u8** (`.m3u8`): 通用文本格式, 几乎所有播放器都认。文件路径用
///   `source_name/relative_path` 拼成 (类似 NAS 路径), 让另一端用 basename
///   也能模糊匹配, 跨机/跨平台 OK。
/// - **JSON** (`.json`): Primuse 自己的格式, 带 song.id 完整匹配 + 元数据
///   (artist / album / duration / format), 同 Primuse 用户互发能完美还原。
/// - **CSV** (`.csv`): 表格, 列是歌名、艺人、专辑、时长(秒)、ISRC(`PlaylistCSVExport`)。表格软件能打开,
///   歌单迁移工具也认, 可以借它们导到别的音乐平台。歌单里置灰的占位也写进去。
@MainActor
enum PlaylistExporter {
    enum Format {
        case m3u8
        case json
        case csv

        var fileExtension: String {
            switch self {
            case .m3u8: return "m3u8"
            case .json: return "json"
            case .csv: return "csv"
            }
        }

        var mimeType: String {
            switch self {
            case .m3u8: return "audio/x-mpegurl"
            case .json: return "application/json"
            case .csv: return "text/csv"
            }
        }
    }

    /// 把 `playlist` 导出到 tmp 目录, 返回文件 URL。调用方拿这个 URL
    /// 喂 ShareSheet。
    static func export(
        playlist: Playlist,
        songs: [Song],
        format: Format,
        sourcesStore: SourcesStore
    ) throws -> URL {
        try export(playlist: playlist, format: format, sourcesStore: sourcesStore) { visit in
            _ = visit(songs)
            return true
        }
    }

    enum ExportError: LocalizedError {
        /// 歌单的歌读到一半读不出来:不导出一份缺了后半的文件。
        case unreadable

        var errorDescription: String? { String(localized: "library_preparing") }
    }

    /// 分批导出:`batches` 把歌一批一批交给 `visit`(返回 `false` 表示读不出来),每一批写进文件就放掉,
    /// 整张歌单不在内存里。读失败时抛 `ExportError.unreadable` 并删掉写了一半的文件。
    /// CSV 那一种另外可以带上:每首歌的 ISRC(`csvISRC`,按歌曲 id 查),以及接在最后的几行(歌单里的置灰占位)。
    static func export(
        playlist: Playlist,
        format: Format,
        sourcesStore: SourcesStore,
        csvISRC: @escaping (String) -> String? = { _ in nil },
        csvTrailingRows: [PlaylistCSVExport.Row] = [],
        batches: (_ visit: ([Song]) -> Bool) -> Bool
    ) throws -> URL {
        let safeName = sanitizeFileName(playlist.name)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(safeName).\(format.fileExtension)")
        try? FileManager.default.removeItem(at: url)
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        let handle = try FileHandle(forWritingTo: url)
        var succeeded = false
        defer {
            try? handle.close()
            if !succeeded { try? FileManager.default.removeItem(at: url) }
        }
        var failure: Error?
        func write(_ text: String) {
            guard failure == nil else { return }
            do { try handle.write(contentsOf: Data(text.utf8)) } catch { failure = error }
        }

        switch format {
        case .m3u8:
            write(m3u8Header(playlist: playlist).joined(separator: "\n"))
            let complete = batches { songs in
                for line in m3u8Lines(for: songs, sourcesStore: sourcesStore) { write("\n" + line) }
                return failure == nil
            }
            guard complete else { throw ExportError.unreadable }
        case .json:
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            // 与整份一次编码时同样的排版(键按字母序、缩进两格):头部、歌单、逐条歌曲各自编码后按层级缩进拼起来。
            let entry = PrimusePlaylistFile.PlaylistEntry(
                name: playlist.name, createdAt: playlist.createdAt, updatedAt: playlist.updatedAt,
                kind: playlist.id == MusicLibrary.likedSongsPlaylistID ? PlaylistImportDestinationPolicy.likedKindMarker : nil
            )
            let playlistJSON = indented(String(decoding: try encoder.encode(entry), as: UTF8.self), by: 2).dropFirst(2)
            write("{\n  \"exportedAt\" : \"\(ISO8601DateFormatter().string(from: Date()))\",\n  \"format\" : \"primuse-playlist\",\n")
            write("  \"playlist\" : \(playlistJSON),\n  \"tracks\" : [\n")
            var wroteTrack = false
            let complete = batches { songs in
                for song in songs {
                    guard let data = try? encoder.encode(trackEntry(for: song)) else { failure = CocoaError(.coderInvalidValue); break }
                    write((wroteTrack ? ",\n" : "") + indented(String(decoding: data, as: UTF8.self), by: 4))
                    wroteTrack = true
                }
                return failure == nil
            }
            guard complete else { throw ExportError.unreadable }
            write("\n  ],\n  \"version\" : 1\n}")
        case .csv:
            do { try handle.write(contentsOf: PlaylistCSVExport.byteOrderMark) } catch { failure = error }
            write(PlaylistCSVExport.headerLine)
            let complete = batches { songs in
                for song in songs { write(PlaylistCSVExport.line(for: csvRow(for: song, isrc: csvISRC(song.id)))) }
                return failure == nil
            }
            guard complete else { throw ExportError.unreadable }
            for row in csvTrailingRows { write(PlaylistCSVExport.line(for: row)) }
        }
        if let failure { throw failure }
        succeeded = true
        return url
    }

    private static func indented(_ text: String, by spaces: Int) -> String {
        let pad = String(repeating: " ", count: spaces)
        return text.split(separator: "\n", omittingEmptySubsequences: false).map { pad + $0 }.joined(separator: "\n")
    }

    #if os(macOS)
    /// macOS: 异步弹 `NSSavePanel`（不阻塞 `@MainActor`），原子覆盖已有目标，
    /// 无论保存成功、取消或失败都清理临时目录里的 `exportedURL`。
    @discardableResult
    static func presentSavePanelAsync(for exportedURL: URL) async throws -> Bool {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: exportedURL) }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = exportedURL.lastPathComponent
        if let type = UTType(filenameExtension: exportedURL.pathExtension) {
            panel.allowedContentTypes = [type]
        }
        panel.canCreateDirectories = true
        let response: NSApplication.ModalResponse = await withCheckedContinuation { continuation in
            if let host = savePanelHostWindow() {
                panel.beginSheetModal(for: host) { continuation.resume(returning: $0) }
            } else {
                panel.begin { continuation.resume(returning: $0) }
            }
        }
        guard response == .OK, let destination = panel.url else { return false }
        try deliverExportedFile(from: exportedURL, to: destination, removeSource: false)
        return true
    }

    /// 兼容同步调用方的非阻塞入口：通过 `beginSheetModal` / `begin` 异步弹出保存面板，
    /// 原子替换目标并始终清理临时导出文件。
    @discardableResult
    static func presentSavePanel(
        for exportedURL: URL,
        onError: (@MainActor (Error) -> Void)? = nil
    ) throws -> Bool {
        guard FileManager.default.fileExists(atPath: exportedURL.path) else {
            throw CocoaError(.fileNoSuchFile)
        }
        Task { @MainActor in
            do {
                _ = try await presentSavePanelAsync(for: exportedURL)
            } catch {
                plog("⚠️ Save panel export failed: \(error.localizedDescription)")
                if let onError {
                    onError(error)
                } else if let host = savePanelHostWindow() ?? NSApp.windows.first(where: \.isVisible) {
                    let alert = NSAlert()
                    alert.alertStyle = .warning
                    alert.messageText = String(localized: "songs_export_failed")
                    alert.informativeText = error.localizedDescription
                    alert.beginSheetModal(for: host, completionHandler: nil)
                }
            }
        }
        return true
    }

    /// 将临时导出文件交付到目标路径：目标已存在时先拷至同卷暂存位置再用 `replaceItemAt`
    /// 原子替换，失败不会破坏原文件；`removeSource` 为 true 时在退出时清理临时文件。
    static func deliverExportedFile(
        from exportedURL: URL,
        to destination: URL,
        removeSource: Bool = true
    ) throws {
        let fm = FileManager.default
        let sameFile = exportedURL.standardizedFileURL == destination.standardizedFileURL
        defer {
            if removeSource && !sameFile {
                try? fm.removeItem(at: exportedURL)
            }
        }
        guard !sameFile else { return }

        if fm.fileExists(atPath: destination.path) {
            if let replacementDir = try? fm.url(
                for: .itemReplacementDirectory,
                in: .userDomainMask,
                appropriateFor: destination,
                create: true
            ) {
                defer { try? fm.removeItem(at: replacementDir) }
                let staging = replacementDir.appendingPathComponent(destination.lastPathComponent)
                try fm.copyItem(at: exportedURL, to: staging)
                _ = try fm.replaceItemAt(
                    destination,
                    withItemAt: staging,
                    backupItemName: nil,
                    options: []
                )
            } else {
                let staging = destination.deletingLastPathComponent().appendingPathComponent(
                    ".\(destination.lastPathComponent).primuse-export-\(UUID().uuidString)"
                )
                defer { try? fm.removeItem(at: staging) }
                try fm.copyItem(at: exportedURL, to: staging)
                _ = try fm.replaceItemAt(
                    destination,
                    withItemAt: staging,
                    backupItemName: nil,
                    options: []
                )
            }
        } else {
            try fm.copyItem(at: exportedURL, to: destination)
        }
    }

    private static func savePanelHostWindow() -> NSWindow? {
        if let key = NSApp.keyWindow, key.isVisible, key.attachedSheet == nil { return key }
        if let main = NSApp.mainWindow, main.isVisible, main.attachedSheet == nil { return main }
        return nil
    }
    #endif

    // MARK: - m3u8

    private static func m3u8Header(playlist: Playlist) -> [String] {
        var lines: [String] = []
        lines.append("#EXTM3U")
        lines.append("#PLAYLIST:\(sanitizeM3ULine(playlist.name))")
        if playlist.id == MusicLibrary.likedSongsPlaylistID {
            // A comment to every other player; tells Primuse where this belongs.
            lines.append(PlaylistImportDestinationPolicy.m3uKindLine(
                marker: PlaylistImportDestinationPolicy.likedKindMarker
            ))
        }
        return lines
    }

    static func m3u8Lines(for songs: [Song], sourcesStore: SourcesStore) -> [String] {
        let sourceNamesByID = Dictionary(
            sourcesStore.allSources.map { ($0.id, sanitizeM3ULine($0.name)) },
            uniquingKeysWith: { first, _ in first }
        )
        var lines: [String] = []
        lines.reserveCapacity(songs.count * 2)
        for song in songs {
            // EXTINF: 时长 (秒, 整数), 艺术家 - 歌曲名
            let duration = max(0, song.duration.rounded().finiteInt())
            let displayArtist = sanitizeM3ULine(song.artistName ?? "")
            let songTitle = sanitizeM3ULine(song.title)
            let title = displayArtist.isEmpty ? songTitle : "\(displayArtist) - \(songTitle)"
            lines.append("#EXTINF:\(duration),\(title)")
            // 把源名拼到路径前面, 让对端肉眼能区分 (匹配仍走 basename)
            let sourceName = sourceNamesByID[song.sourceID] ?? "?"
            let cleanPath = sanitizeM3ULine(song.filePath)
            let relPath = cleanPath.hasPrefix("/") ? cleanPath : "/" + cleanPath
            let exportedPath = "\(sourceName)\(relPath)"
            lines.append(exportedPath.hasPrefix("#") ? "./\(exportedPath)" : exportedPath)
        }
        return lines
    }

    // MARK: - CSV

    /// 按给好的行写 CSV(歌与置灰占位已经按歌单里的先后排好)。
    static func exportCSV(playlist: Playlist, rows: [PlaylistCSVExport.Row]) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(sanitizeFileName(playlist.name)).\(Format.csv.fileExtension)")
        try? FileManager.default.removeItem(at: url)
        try PlaylistCSVExport.document(rows).write(to: url, options: .atomic)
        return url
    }

    static func csvRow(for song: Song, isrc: String?) -> PlaylistCSVExport.Row {
        PlaylistCSVExport.Row(
            title: song.title, artist: song.artistName, album: song.albumTitle,
            duration: song.duration > 0 ? song.duration : nil, isrc: isrc
        )
    }

    static func csvRow(for pending: PlaylistPendingEntry) -> PlaylistCSVExport.Row {
        PlaylistCSVExport.Row(
            title: pending.title, artist: pending.artists.isEmpty ? nil : pending.artistLine,
            album: pending.album, duration: pending.duration, isrc: pending.isrc
        )
    }

    // MARK: - JSON

    /// JSON 格式 — Primuse-native, 带完整元数据。导入方按 song.id 优先匹配,
    /// 找不到 fallback 到 title+artist。
    struct PrimusePlaylistFile: Codable {
        let format: String  // "primuse-playlist"
        let version: Int
        let exportedAt: Date
        let playlist: PlaylistEntry
        let tracks: [TrackEntry]

        struct PlaylistEntry: Codable {
            let name: String
            let createdAt: Date
            let updatedAt: Date
            /// "liked" for the built-in liked list, absent otherwise and in
            /// files written before the field existed. Lets the importing
            /// device offer the liked list as the destination.
            var kind: String? = nil
        }

        struct TrackEntry: Codable {
            let songID: String           // 同 Primuse 实例完美匹配
            let title: String
            let artistName: String?
            let albumTitle: String?
            let durationSec: Int?
            let trackNumber: Int?
            let discNumber: Int?
            let fileFormat: String?      // 信息性, 不参与匹配
            let filePath: String         // basename 兜底匹配
            let sourceName: String?      // 信息性
        }
    }

    private static func trackEntry(for song: Song) -> PrimusePlaylistFile.TrackEntry {
        PrimusePlaylistFile.TrackEntry(
            songID: song.id,
            title: song.title,
            artistName: song.artistName,
            albumTitle: song.albumTitle,
            durationSec: song.duration.isFinite && song.duration > 0
                ? song.duration.finiteInt()
                : nil,
            trackNumber: song.trackNumber,
            discNumber: song.discNumber,
            fileFormat: song.fileFormat.displayName,
            filePath: song.filePath,
            sourceName: nil
        )
    }

    // MARK: - Helpers

    private static func sanitizeM3ULine(_ value: String) -> String {
        var result = ""
        result.reserveCapacity(value.count)
        var previousWasSpace = false
        for scalar in value.unicodeScalars {
            let replace = CharacterSet.controlCharacters.contains(scalar)
                || scalar == "\n" || scalar == "\r"
            if replace {
                if !previousWasSpace { result.append(" ") }
                previousWasSpace = true
            } else {
                result.unicodeScalars.append(scalar)
                previousWasSpace = CharacterSet.whitespacesAndNewlines.contains(scalar)
            }
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 把歌单名压成合法文件名 — 去掉文件系统不喜欢的字符 + 截断到 80 字符。
    private static func sanitizeFileName(_ raw: String) -> String {
        let illegal = CharacterSet(charactersIn: "/\\:?*\"<>|\0")
        let cleaned = raw.unicodeScalars.map { illegal.contains($0) ? "_" : Character($0) }
        let str = String(cleaned).trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmed = str.isEmpty ? "playlist" : str
        return String(trimmed.prefix(80))
    }
}
