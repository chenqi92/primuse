#if os(tvOS)
import Foundation
import PrimuseKit

enum TVPlaybackMetadataPolicy {
    static func supports(_ type: MusicSourceType) -> Bool {
        type == .local || [.smb, .nfs, .ftp, .sftp].contains(type)
            || TVMetadataReaderPool.resolvedStreamTypes.contains(type)
    }

    /// 这些网盘播放时读标签和音频走同一条外网:等歌先缓冲一会儿再读,读不完也不反复试。
    static func sharesTheLineWithPlayback(_ type: MusicSourceType) -> Bool {
        [.baiduPan, .aliyunDrive, .googleDrive, .oneDrive, .dropbox, .drime, .pan115, .pan123, .guangya, .pcloud, .s3].contains(type)
    }

    static let pauseBeforeReading: Duration = .seconds(12)
}

actor TVMetadataInspectionStore {
    static let shared = TVMetadataInspectionStore()

    private struct Entry: Codable, Equatable {
        let metadata: String
        let sidecars: String?
    }

    /// 追加文件里的一行:一首歌最新的记录。
    private struct Line: Codable {
        let k: String
        let m: String
        let s: String?
    }

    /// 攒够这么多首就追加一次,不等定时器。
    static let batchSize = 16
    /// 追加文件至少攒到这么多行才并回整份;整份更大时按它的四分之一算。
    static let minimumLinesToCompact = 2_000

    private let url: URL
    private let logURL: URL
    private let flushDelay: Duration
    /// 整份(两万首约 3 MB)加上后来追加的。第一次用到时才读,不在建它的那个线程上读。
    private lazy var entries: [String: Entry] = loadEntries()
    /// 还没落盘的那几条的键。
    private var pendingKeys: Set<String> = []
    private var loggedLineCount = 0
    private var flushTask: Task<Void, Never>?
    private(set) var writeCount = 0
    private(set) var bytesWritten = 0

    init(url: URL? = nil, flushDelay: Duration = .seconds(10)) {
        self.flushDelay = flushDelay
        self.url = url ?? FileManager.default.primuseDirectoryURL(for: .cachesDirectory)
            .appendingPathComponent("Primuse/tv-metadata-inspections.json")
        logURL = self.url.appendingPathExtension("log")
    }

    /// 整份缺了只剩追加的(或反过来)也照用:每条都带着歌自己的签名,对不上的重读一次。
    private func loadEntries() -> [String: Entry] {
        let decoder = JSONDecoder()
        var loaded = (try? Data(contentsOf: url))
            .flatMap { try? decoder.decode([String: Entry].self, from: $0) } ?? [:]
        guard let log = try? Data(contentsOf: logURL) else { return loaded }
        for bytes in log.split(separator: 0x0A) {
            loggedLineCount += 1
            // 写到一半被结束的那一行读不懂,跳过;它之后的一批另起一行,不受影响。
            guard let line = try? decoder.decode(Line.self, from: bytes) else { continue }
            loaded[line.k] = Entry(metadata: line.m, sidecars: line.s)
        }
        return loaded
    }

    func isCurrent(_ song: Song, sidecars: SidecarDirectoryIndex<TVDirEntry>? = nil) async -> Bool {
        guard !SongContentMetadata.needsInspection(song) else { return false }
        guard let entry = entries[key(song)], entry.metadata == signature(song) else { return false }
        let assets = MetadataAssetStore.shared
        if song.coverArtFileName == assets.expectedCoverFileName(for: song.id),
           await assets.cachedCoverData(forSongID: song.id) == nil { return false }
        if song.lyricsFileName == assets.expectedLyricsFileName(for: song.id),
           await assets.cachedLyrics(forSongID: song.id) == nil { return false }
        guard let sidecars else { return true }
        return entry.sidecars == Self.sidecarSignature(song, sidecars: sidecars)
    }

    func isCurrent(
        _ existing: Song,
        or reconciled: Song,
        sidecars: SidecarDirectoryIndex<TVDirEntry>? = nil
    ) async -> Bool {
        if await isCurrent(existing, sidecars: sidecars) { return true }
        return await isCurrent(reconciled, sidecars: sidecars)
    }

    /// 读完一首记一条。攒够一批就追加到文件末尾,不到一批的隔几秒也写下去,进程随时被结束最多重读这一批。
    func record(_ song: Song, sidecars: SidecarDirectoryIndex<TVDirEntry>? = nil, complete: Bool) {
        guard complete else { return }
        let id = key(song)
        let entry = Entry(metadata: signature(song),
                          sidecars: sidecars.map { Self.sidecarSignature(song, sidecars: $0) } ?? entries[id]?.sidecars)
        guard entries[id] != entry else { return }
        entries[id] = entry
        pendingKeys.insert(id)
        if pendingKeys.count.isMultiple(of: Self.batchSize) { return flush() }
        guard flushTask == nil else { return }
        flushTask = Task { [weak self, flushDelay] in
            do { try await Task.sleep(for: flushDelay) } catch { return }
            await self?.flushOnTimer()
        }
    }

    /// The committed scan index survives relaunch; replaying it needs no file reads.
    func observeCommittedIndex(sourceID: String, index: [String: SourceSyncIndexedItem]) {
        for item in index.values where !item.isDirectory {
            let observed = item.sidecarFingerprint ?? ""
            for songID in item.songIDs {
                let id = TVScanPipelinePolicy.hash32(sourceID + "\u{0}" + songID)
                guard entries[id]?.sidecars != observed else { continue }
                entries[id] = Entry(metadata: "", sidecars: observed)
                pendingKeys.insert(id)
            }
        }
    }

    private func flushOnTimer() {
        guard !Task.isCancelled else { return }
        flush()
    }

    /// 把还没落盘的几条追加上去。整源扫描收尾(含取消)与 App 进后台时也会调用:电视切走后进程很快被挂起,
    /// 不等定时器的话最后几秒读过的歌下次会重读一遍。没有新记录时什么都不写。
    func flush() {
        flushTask?.cancel()
        flushTask = nil
        guard !pendingKeys.isEmpty else { return }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if loggedLineCount + pendingKeys.count > max(Self.minimumLinesToCompact, entries.count / 4) {
                try compact()
            } else {
                try appendPending()
            }
            // 写不下去就留着,下一批再试。
            pendingKeys.removeAll()
        } catch {
            plog("⚠️ TV metadata inspections not saved: \(error.localizedDescription)")
        }
    }

    /// 前后各一个换行:上一次写到一半的残行不会和这一批连在一起。
    private func appendPending() throws {
        let encoder = JSONEncoder()
        var chunk = Data([0x0A])
        for key in pendingKeys {
            guard let entry = entries[key] else { continue }
            chunk.append(try encoder.encode(Line(k: key, m: entry.metadata, s: entry.sidecars)))
            chunk.append(0x0A)
        }
        if !FileManager.default.fileExists(atPath: logURL.path) { try Data().write(to: logURL) }
        let handle = try FileHandle(forWritingTo: logURL)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: chunk)
        loggedLineCount += pendingKeys.count
        writeCount += 1
        bytesWritten += chunk.count
    }

    /// 并成一份新的整份,再丢掉追加的。两步之间被结束也没关系:追加的重放一遍,内容不比整份新。
    private func compact() throws {
        let data = try JSONEncoder().encode(entries)
        try data.write(to: url, options: .atomic)
        try? FileManager.default.removeItem(at: logURL)
        loggedLineCount = 0
        writeCount += 1
        bytesWritten += data.count
    }

    private func key(_ song: Song) -> String {
        TVScanPipelinePolicy.hash32(song.sourceID + "\u{0}" + song.id)
    }

    private func signature(_ song: Song) -> String {
        // Include the inspected values as well as byte identity: a crash before
        // the library write, snapshot replacement, or a newer reader must retry.
        var inspected = song
        inspected.albumID = nil
        inspected.artistID = nil
        inspected.titlePinyin = nil
        inspected.artistPinyin = nil
        inspected.albumPinyin = nil
        inspected.dateAdded = .distantPast
        inspected.serverPlayCount = nil
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = (try? encoder.encode(inspected)) ?? Data()
        return TVScanPipelinePolicy.hash32("\(Self.parserVersion(for: song)):" + data.base64EncodedString())
    }

    /// 旧记录可能把缺失的时长或年份记成已读。只让受影响的行重读一次，
    /// 确实没有年份的文件在新版本读完后仍可命中缓存。
    private static func parserVersion(for song: Song) -> Int {
        if song.fileFormat == .dsf, !song.duration.isFinite || song.duration <= 0 { return 2 }
        let canRecoverYear = song.fileFormat == .flac || (song.isCueTrack && !song.isDiscImageTrack)
        if canRecoverYear, (song.year ?? 0) <= 0, song.userMetadataEditedAt == nil { return 2 }
        return 1
    }

    private static func sidecarSignature(_ song: Song, sidecars: SidecarDirectoryIndex<TVDirEntry>) -> String {
        let basename = ((song.filePath as NSString).lastPathComponent as NSString).deletingPathExtension
        // CUE 虚拟分轨的歌词可能是按曲目分开的文件,名字和整轨不同名;把它们也
        // 算进来,后来补进目录的分轨歌词下次扫描才会被读到。没有这类文件的目录
        // 签名和以前完全一样,不会因为升级把所有 CUE 分轨重读一遍。
        return sidecars.snapshotFingerprint(
            selectedPaths: [
                sidecars.sameNameCover(basename: basename)?.path ?? sidecars.folderCover()?.path,
                sidecars.sameNameLyrics(basename: basename)?.path,
                sidecars.sameNameMusicVideo(basename: basename)?.path,
            ],
            includingCueTrackLyrics: song.isCueTrack
        ) ?? ""
    }
}

actor TVMetadataReadAudit {
    var failures = 0
    /// 这一段窗口里的远端请求统计,扫描器每读完一批歌取走一次打日志。
    private var window = TVScanReadStatistics()

    func failed() { failures += 1 }

    func requestCompleted(bytes: Int, seconds: Double) {
        window.recordRequest(bytes: bytes, seconds: seconds)
    }

    func requestFailed(_ error: any Error, seconds: Double) {
        failures += 1
        guard !(error is CancellationError) else { return }
        window.recordFailure(timedOut: (error as? URLError)?.code == .timedOut, seconds: seconds)
    }

    func takeWindow() -> TVScanReadStatistics {
        defer { window = TVScanReadStatistics() }
        return window
    }
}

struct TVAuditedMetadataReader: ByteRangeReader {
    let reader: any ByteRangeReader
    let audit: TVMetadataReadAudit

    func contentLength() async throws -> Int64 {
        do { return try await reader.contentLength() }
        catch { await audit.failed(); throw error }
    }
    func read(offset: Int64, length: Int64) async throws -> Data {
        let startedAt = ProcessInfo.processInfo.systemUptime
        do {
            let data = try await reader.read(offset: offset, length: length)
            await audit.requestCompleted(bytes: data.count,
                                         seconds: ProcessInfo.processInfo.systemUptime - startedAt)
            return data
        } catch {
            await audit.requestFailed(error, seconds: ProcessInfo.processInfo.systemUptime - startedAt)
            throw error
        }
    }
    func close() async { await reader.close() }
}
#endif
