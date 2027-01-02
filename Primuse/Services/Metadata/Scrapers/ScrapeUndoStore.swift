import Foundation
import Observation
import PrimuseKit

/// 「撤销刮削」的存档：单曲刮削保存之前，这首歌的标签、封面、歌词是什么样。
///
/// 每首歌一条，只留最近刮过的 `maximumRecords` 首。索引是一份小 JSON，图和歌词原文按内容哈希另存在
/// `files/` 里；没有记录再用到的随下一次保存清掉。只在本机，不随 iCloud 同步：撤销的结果照常同步。
@MainActor
@Observable
final class ScrapeUndoStore {
    /// 歌曲 id → 存档，最多 `maximumRecords` 条。
    // crash-pattern: allow song-id-collection-property bounded by maximumRecords most recent single-song scrapes
    private(set) var records: [String: ScrapeUndoRecord] = [:]
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var writeTail: Task<Void, Never>?
    /// 正在存的每一份用到的文件：记录还没排进索引，清理时先留着。
    @ObservationIgnored private var pendingFiles: [UUID: Set<String>] = [:]
    private let directory: URL

    init(directory: URL = ScrapeUndoStore.defaultDirectory()) {
        self.directory = directory
        loadTask = Task { @MainActor [weak self] in await self?.load() }
    }
}

extension ScrapeUndoStore {
    static let shared = ScrapeUndoStore()
    nonisolated static let maximumRecords = 100
    /// 大过这个的封面不留底：撤销时这张图改不回来，别的照常。
    nonisolated static let maximumFileBytes = 12 * 1_024 * 1_024

    nonisolated static func defaultDirectory() -> URL {
        // tvOS 上 Application Support 写不进去，曲库也都在 Caches/Primuse。
        #if os(tvOS)
        let base = FileManager.default.primuseDirectoryURL(for: .cachesDirectory)
        #else
        let base = FileManager.default.primuseDirectoryURL(for: .applicationSupportDirectory)
        #endif
        return base.appendingPathComponent("Primuse", isDirectory: true)
            .appendingPathComponent("scrape-undo", isDirectory: true)
    }

    /// 等存档读完。菜单直接看 `records`，读完它自己会重算。
    func prepare() async { await loadTask?.value }

    private func load() async {
        let index = Self.indexURL(in: directory)
        let saved = await Task.detached(priority: .utility) { () -> [ScrapeUndoRecord] in
            guard let data = try? Data(contentsOf: index) else { return [] }
            return (try? JSONDecoder().decode([ScrapeUndoRecord].self, from: data)) ?? []
        }.value
        for record in saved where records[record.songID] == nil { records[record.songID] = record }
    }

    /// 刮削保存完了：真的改了什么就留一条。连着刮几次并成一条，撤销回到第一次之前。
    /// 同一次刮削可以调两次：本机改完先留一份，音乐源写完再补全，后一份顶掉前一份。
    func finish(_ capture: ScrapeUndoCapture, after song: Song) async {
        guard let saved = await capture.finish(after: song) else { return }
        await prepare()
        let earlier = await capture.earlierRecord(records[song.id])
        await save(saved.record, files: saved.files, over: earlier)
    }

    private func save(_ record: ScrapeUndoRecord, files: [String: Data], over earlier: ScrapeUndoRecord?) async {
        let saving = UUID()
        pendingFiles[saving] = Set(files.keys)
        // 和写索引、清文件排在同一条队里：清理时看见正在写的临时文件会当成没人用的删掉，这一份就存不成了。
        let directory = directory, previous = writeTail
        let write = Task.detached(priority: .utility) { () -> Bool in
            await previous?.value
            return Self.writeFiles(files, in: directory)
        }
        writeTail = Task { _ = await write.value }
        let stored = await write.value
        pendingFiles[saving] = nil
        guard stored else {
            // 原来的内容没能留底，留着旧记录也对不上了。
            plog("⚠️ Scrape undo: could not keep the previous content song=\(record.songID.prefix(12))")
            replace(nil, forSongID: record.songID)
            return
        }
        let merged = ScrapeUndoPolicy.merged(earlier, record)
        plog("Scrape undo: kept previous state song=\(record.songID.prefix(12)) tags=\(merged.tags.count) cover=\(merged.cover != nil) lyrics=\(merged.lyrics != nil)")
        replace(merged.isEmpty ? nil : merged, forSongID: record.songID)
    }

    func replace(_ record: ScrapeUndoRecord?, forSongID songID: String) {
        guard record != nil || records[songID] != nil else { return }
        records[songID] = record
        if records.count > Self.maximumRecords {
            let newest = records.values
                .sorted { $0.savedAt.timeIntervalSinceReferenceDate > $1.savedAt.timeIntervalSinceReferenceDate }
                .prefix(Self.maximumRecords)
            records = Dictionary(newest.map { ($0.songID, $0) }, uniquingKeysWith: { first, _ in first })
        }
        let snapshot = Array(records.values)
        let keeping = snapshot.reduce(into: Set(pendingFiles.values.joined())) { $0.formUnion($1.storedFiles) }
        let directory = directory, previous = writeTail
        writeTail = Task.detached(priority: .utility) {
            await previous?.value
            Self.writeIndex(snapshot, keeping: keeping, in: directory)
        }
    }

    func remove(songIDs: [String]) {
        for songID in songIDs { replace(nil, forSongID: songID) }
    }

    /// 等排着的写盘做完（测试用）。
    func waitForWrites() async { await writeTail?.value }

    func data(named name: String?) async -> Data? {
        guard let name else { return nil }
        let url = Self.filesURL(in: directory).appendingPathComponent(name)
        return await Task.detached(priority: .userInitiated) { try? Data(contentsOf: url) }.value
    }

    func lyrics(named name: String?) async -> [LyricLine]? {
        guard let data = await data(named: name) else { return nil }
        return try? JSONDecoder().decode([LyricLine].self, from: data)
    }

    // MARK: - 文件

    private nonisolated static func indexURL(in directory: URL) -> URL {
        directory.appendingPathComponent("index.json")
    }

    private nonisolated static func filesURL(in directory: URL) -> URL {
        directory.appendingPathComponent("files", isDirectory: true)
    }

    private nonisolated static func writeFiles(_ files: [String: Data], in directory: URL) -> Bool {
        guard !files.isEmpty else { return true }
        let folder = filesURL(in: directory)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for (name, data) in files {
                let url = folder.appendingPathComponent(name)
                // 名字就是内容哈希，同名的不用再写。
                if !FileManager.default.fileExists(atPath: url.path) { try data.write(to: url, options: .atomic) }
            }
            return true
        } catch {
            plog("⚠️ Scrape undo: file write failed: \(error.localizedDescription)")
            return false
        }
    }

    private nonisolated static func writeIndex(_ records: [ScrapeUndoRecord], keeping names: Set<String>, in directory: URL) {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try JSONEncoder().encode(records).write(to: indexURL(in: directory), options: .atomic)
        } catch {
            // 索引没写成就不清文件：磁盘上那份旧索引可能还指着它们。
            plog("⚠️ Scrape undo: index write failed: \(error.localizedDescription)")
            return
        }
        let folder = filesURL(in: directory)
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where !names.contains(name) {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
    }
}
