import CryptoKit
import Foundation

/// 剧本的磁盘缓存：Caches/SongScripts/v<格式版本>-c<标签版本>/<键>.plist，一首一个文件。
/// 读命中时把文件的修改时间改成现在；写入后超过上限就按修改时间删最旧的。版本号一变，第一次访问时
/// 删掉别的版本目录。整个缓存从不读进内存，一次只读一首。
public actor SongScriptStore {
    public static let shared = SongScriptStore()
    public static let defaultCapacity = 500

    private struct Entry: Codable {
        var script: SongScript
        /// 分析时那个本地文件的「大小:修改时间」；对不上就当没有。
        var fileVersion: String?
    }

    private let root: URL
    private let capacity: Int
    private var prepared = false

    public init(directory: URL? = nil, capacity: Int = SongScriptStore.defaultCapacity) {
        root = directory ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SongScripts", isDirectory: true)
        self.capacity = max(1, capacity)
    }

    public nonisolated static var versionDirectoryName: String {
        "v\(SongScript.formatVersion)-c\(SongScriptSoundCue.version)"
    }

    private var directory: URL { root.appendingPathComponent(Self.versionDirectoryName, isDirectory: true) }

    /// 缓存键：照 ReplayGain 分析缓存的字段（源、id、路径、版本、大小、修改时间、时长、CUE 起止、SACD 轨号），
    /// 再加上分析区间（播放时间段），同一个文件里的几首、设了不同时间段的同一首都各算各的。
    public nonisolated static func key(for song: Song) -> String {
        let window = SongScriptAnalysisPolicy.window(for: song)
        let applied = song.appliedPlaybackRange
        let fields = [
            song.sourceID, song.id, song.filePath, song.revision ?? "",
            String(song.fileSize), String(song.lastModified?.timeIntervalSince1970 ?? 0),
            String(song.cueStartTime ?? 0), String(song.cueEndTime ?? -1), String(song.sacdTrackNumber ?? 0),
            String(applied?.start ?? -1), String(applied?.end ?? -1),
            String(window.fileStart), String(window.fileEnd ?? -1),
        ]
        return SHA256.hash(data: Data(fields.joined(separator: "\u{1f}").utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    /// 本地文件的「大小:修改时间」；`ipod-library://` 这类不是文件的返回 nil。
    public nonisolated static func fileVersion(of url: URL) -> String? {
        guard url.isFileURL, let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else {
            return nil
        }
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(size):\(modified)"
    }

    public func script(forKey key: String, fileVersion: String?) -> SongScript? {
        prepareIfNeeded()
        let url = fileURL(for: key)
        guard let data = try? Data(contentsOf: url) else { return nil }
        guard let entry = try? PropertyListDecoder().decode(Entry.self, from: data),
              entry.script.version == SongScript.formatVersion, entry.script.isConsistent else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        if let fileVersion, let stored = entry.fileVersion, stored != fileVersion { return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        return entry.script
    }

    public func store(_ script: SongScript, forKey key: String, fileVersion: String?) {
        prepareIfNeeded()
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        guard script.isConsistent,
              let data = try? encoder.encode(Entry(script: script, fileVersion: fileVersion)) else { return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: fileURL(for: key), options: .atomic)
        } catch {
            return
        }
        prune()
    }

    public func removeAll() {
        try? FileManager.default.removeItem(at: root)
        prepared = false
    }

    /// 目录里现有几条（测试用）。
    public func count() -> Int {
        (try? FileManager.default.contentsOfDirectory(atPath: directory.path))?
            .filter { $0.hasSuffix(".plist") }.count ?? 0
    }

    private func fileURL(for key: String) -> URL {
        directory.appendingPathComponent(key).appendingPathExtension("plist")
    }

    /// 第一次访问时删掉别的版本目录。
    private func prepareIfNeeded() {
        guard !prepared else { return }
        prepared = true
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return }
        for name in names where name != Self.versionDirectoryName {
            try? FileManager.default.removeItem(at: root.appendingPathComponent(name))
        }
    }

    private func prune() {
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]
        ) else { return }
        let scripts = files.filter { $0.pathExtension == "plist" }
        guard scripts.count > capacity else { return }
        let dated = scripts.map { url -> (URL, Date) in
            let date = (try? url.resourceValues(forKeys: Set(keys)))?.contentModificationDate ?? .distantPast
            return (url, date)
        }
        for (url, _) in dated.sorted(by: { $0.1 < $1.1 }).prefix(scripts.count - capacity) {
            try? FileManager.default.removeItem(at: url)
        }
    }
}
