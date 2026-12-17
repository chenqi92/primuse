import Foundation
import PrimuseKit

extension Notification.Name {
    static let primusePodcastDownloadsDidChange = Notification.Name("primuse.podcastDownloadsDidChange")
}

/// 下载到本机的单集。和曲库的离线缓存是两套:那套按音乐源分目录、受源的缓存配额管,
/// 单集不属于任何音乐源,所以单独放 `Application Support/Primuse/Podcasts/Downloads`,
/// 不进 iCloud 备份。播放时有本机文件就直接放本机文件。
@MainActor
@Observable
final class PodcastDownloadStore {

    /// 下载中/排队/失败的;下载好的在 `records` 里。
    private(set) var states: [String: State] = [:]
    private(set) var records: [String: Record] = [:]

    @ObservationIgnored private var queue: [(episode: PodcastEpisode, showID: String)] = []
    @ObservationIgnored private var tasks: [Int: (task: URLSessionDownloadTask, episodeID: String, showID: String, ext: String)] = [:]
    @ObservationIgnored private var lastProgressPublish: [String: Date] = [:]
    /// 已经开始(含还在解析地址)的下载。并发上限按它算,`tasks` 要等地址解析完才有。
    @ObservationIgnored private var active: [String: (showID: String, token: UUID)] = [:]
    /// 排队或下载中、由「自动下载」发起的单集。下完写进 `Record.automatic`;
    /// 用户手动点了同一集就从这里拿掉,从此按手动算。
    @ObservationIgnored private var pendingAutomatic: Set<String> = []
    @ObservationIgnored private let session: URLSession

    let directory: URL
    private let indexURL: URL
    private let writes = OrderedFileWriter(label: "com.welape.primuse.podcast-downloads")

    init(directory customDirectory: URL? = nil) {
        #if os(tvOS)
        let base = FileManager.default.primuseDirectoryURL(for: .cachesDirectory)
        #else
        let base = FileManager.default.primuseDirectoryURL(for: .applicationSupportDirectory)
        #endif
        directory = customDirectory ?? base.appendingPathComponent("Primuse/Podcasts/Downloads", isDirectory: true)
        indexURL = directory.appendingPathComponent("index.json")
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 6 * 3600
        config.httpAdditionalHeaders = ["User-Agent": PodcastNetwork.userAgent]
        let delegate = PodcastDownloadSessionDelegate()
        session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        delegate.store = self
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var excluded = directory
        try? excluded.setResourceValues(values)
        if let data = try? Data(contentsOf: indexURL),
           let decoded = try? JSONDecoder().decode([String: Record].self, from: data) {
            // 文件被系统清掉的记录不算下载过。
            records = decoded.filter { FileManager.default.fileExists(atPath: directory.appendingPathComponent($0.value.fileName).path) }
        }
    }
}

extension PodcastDownloadStore {
    static let shared = PodcastDownloadStore()

    enum State: Equatable, Sendable {
        case queued
        case downloading(Double)
        case failed(String)
    }

    struct Record: Codable, Equatable, Sendable {
        var episodeID: String
        var showID: String
        var fileName: String
        var bytes: Int64
        var downloadedAt: Date
        /// 是不是「自动下载」下来的。旧版本写的记录没有这个字段(nil),一律按手动算,
        /// 「仅保留最新一集」只清理明确标了自动的。
        var automatic: Bool?
    }

    private static let maximumConcurrent = 2
    static let wifiOnlyKey = "primuse.podcast.autoDownloadWiFiOnly"
    static let deletePlayedKey = "primuse.podcast.deletePlayedDownloads"

    // MARK: - Reading

    func isDownloaded(_ episodeID: String) -> Bool { records[episodeID] != nil }

    func localURL(for episodeID: String) -> URL? {
        guard let record = records[episodeID] else { return nil }
        let url = directory.appendingPathComponent(record.fileName)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    var totalBytes: Int64 { records.values.reduce(0) { $0 + $1.bytes } }

    func bytes(forShowID showID: String) -> Int64 {
        records.values.filter { $0.showID == showID }.reduce(0) { $0 + $1.bytes }
    }

    // MARK: - Writing

    /// 一次按节目分好下载与排队的单集。默认只看自动下载，用户手动认领的也不再清理。
    func downloadIDsByShow(includesManual: Bool = false) -> [String: Set<String>] {
        var ids: [String: Set<String>] = [:]
        for record in records.values where includesManual || record.automatic == true {
            ids[record.showID, default: []].insert(record.episodeID)
        }
        for item in queue where includesManual || pendingAutomatic.contains(item.episode.id) {
            ids[item.showID, default: []].insert(item.episode.id)
        }
        for (id, job) in active where includesManual || pendingAutomatic.contains(id) {
            ids[job.showID, default: []].insert(id)
        }
        return ids
    }

    func download(_ episode: PodcastEpisode, automatic: Bool = false) {
        if automatic {
            // 已经排着或在下的(可能是用户手动排的)不改成自动;失败的重来按这次的发起方算。
            var inFlight = false
            switch states[episode.id] {
            case .queued, .downloading: inFlight = true
            case .failed, nil: break
            }
            if records[episode.id] == nil, !inFlight { pendingAutomatic.insert(episode.id) }
        } else {
            // 用户亲手要的:之前自动排上的、自动下好的都改成手动,不再被自动清理。
            pendingAutomatic.remove(episode.id)
            if records[episode.id]?.automatic == true {
                records[episode.id]?.automatic = false
                persist()
            }
        }
        guard records[episode.id] == nil else { return }
        if case .downloading = states[episode.id] { return }
        if states[episode.id] == .queued { return }
        states[episode.id] = .queued
        queue.append((episode, episode.showID))
        pump()
    }

    func cancel(_ episodeID: String) {
        cancelPending([episodeID])
        pump()
    }

    private func cancelPending(_ ids: Set<String>) {
        queue.removeAll { ids.contains($0.episode.id) }
        for (identifier, entry) in tasks where ids.contains(entry.episodeID) {
            entry.task.cancel()
            tasks.removeValue(forKey: identifier)
            lastProgressPublish[entry.episodeID] = nil
        }
        for id in ids {
            states[id] = nil
            active[id] = nil
        }
        pendingAutomatic.subtract(ids)
    }

    func delete(_ episodeID: String) { deleteEpisodes([episodeID]) }

    func deleteEpisodes(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        cancelPending(ids)
        let removed = ids.compactMap { records.removeValue(forKey: $0)?.fileName }
        pump()
        guard !removed.isEmpty else { return }
        persist(removing: removed)
        NotificationCenter.default.post(name: .primusePodcastDownloadsDidChange, object: self)
    }

    func deleteAll(showID: String? = nil, keeping: Set<String> = []) {
        deleteAll(showIDs: showID.map { [$0] }, keeping: keeping)
    }

    func deleteAll(showIDs: Set<String>?, keeping: Set<String>) {
        func matches(_ showID: String) -> Bool { showIDs?.contains(showID) ?? true }
        var ids = Set(records.values.lazy.filter { matches($0.showID) }.map(\.episodeID))
        for item in queue where matches(item.showID) { ids.insert(item.episode.id) }
        for (id, job) in active where matches(job.showID) { ids.insert(id) }
        deleteEpisodes(ids.subtracting(keeping))
    }

    /// 听完的单集删掉下载(设置里默认打开)。
    func deletePlayedDownloads(isFinished: (String) -> Bool) {
        guard UserDefaults.standard.object(forKey: Self.deletePlayedKey) as? Bool ?? true else { return }
        deleteEpisodes(Set(records.keys.filter(isFinished)))
    }

    /// 刷新到新单集时的自动下载。只用 Wi-Fi 的设置开着时,蜂窝网络下先不下。
    /// Apple TV 只在线听:存储随时会被系统清掉,自动下载的设置是从手机同步过来的,这里不照做。
    func autoDownload(_ episodes: [PodcastEpisode]) {
        #if os(tvOS)
        return
        #else
        guard !episodes.isEmpty else { return }
        let wifiOnly = UserDefaults.standard.object(forKey: Self.wifiOnlyKey) as? Bool ?? true
        if wifiOnly, NetworkMonitor.shared.isExpensive || NetworkMonitor.shared.isConstrained { return }
        for episode in episodes.prefix(10) { download(episode, automatic: true) }
        #endif
    }

    private func pump() {
        while active.count < Self.maximumConcurrent, !queue.isEmpty {
            let next = queue.removeFirst()
            start(next.episode)
        }
    }

    private func start(_ episode: PodcastEpisode) {
        let episodeID = episode.id
        states[episodeID] = .downloading(0)
        let token = UUID()
        active[episodeID] = (episode.showID, token)
        Task { @MainActor in
            do {
                let url = try await PodcastNetwork.reachableURL(for: episode.enclosureURL)
                guard active[episodeID]?.token == token else { return }
                if TrustedHTTPTransport.requiresPlainSocket(for: url) {
                    // 用户放行过的明文主机走 App 自己的明文通道,没有进度,下完一次落盘。
                    try await downloadOverPlainHTTP(url, episode: episode, token: token)
                    return
                }
                var request = URLRequest(url: url)
                request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
                let task = session.downloadTask(with: request)
                tasks[task.taskIdentifier] = (task, episodeID, episode.showID, episode.audioFileExtension)
                task.resume()
            } catch {
                guard active[episodeID]?.token == token else { return }
                fail(episodeID, error.localizedDescription)
            }
        }
    }

    private func downloadOverPlainHTTP(_ url: URL, episode: PodcastEpisode, token: UUID) async throws {
        let (temporary, response) = try await TrustedHTTPTransport.download(from: url, session: session, timeout: 600)
        guard active[episode.id]?.token == token else {
            try? FileManager.default.removeItem(at: temporary)
            return
        }
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            try? FileManager.default.removeItem(at: temporary)
            throw PodcastNetwork.Failure.httpStatus((response as? HTTPURLResponse)?.statusCode ?? 0)
        }
        finish(episodeID: episode.id, showID: episode.showID, ext: episode.audioFileExtension, temporaryURL: temporary)
        pump()
    }

    private func fail(_ episodeID: String, _ message: String) {
        active[episodeID] = nil
        states[episodeID] = .failed(message)
        plog("🎙️ Podcast download failed id=\(episodeID.suffix(8)): \(message)")
        pump()
    }

    fileprivate func finish(episodeID: String, showID: String, ext: String, temporaryURL: URL) {
        // 清理队列上的旧文件和再次下载的文件不能共用路径。
        let fileName = PodcastIdentity.digest(episodeID) + "-" + UUID().uuidString + "." + ext
        let destination = directory.appendingPathComponent(fileName)
        do {
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: temporaryURL, to: destination)
            let bytes = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? Int64) ?? 0
            records[episodeID] = Record(episodeID: episodeID, showID: showID, fileName: fileName, bytes: bytes, downloadedAt: Date(),
                                       automatic: pendingAutomatic.remove(episodeID) != nil)
            states.removeValue(forKey: episodeID)
            active[episodeID] = nil
            persist()
            NotificationCenter.default.post(name: .primusePodcastDownloadsDidChange, object: nil)
            plog("🎙️ Podcast downloaded id=\(episodeID.suffix(8)) \(bytes / 1024)KB")
        } catch {
            fail(episodeID, error.localizedDescription)
        }
    }

    fileprivate func progress(taskID: Int, fraction: Double) {
        guard let entry = tasks[taskID] else { return }
        // 进度一秒最多发布几次,列表里几十行跟着动就够了。
        let now = Date()
        if let last = lastProgressPublish[entry.episodeID], now.timeIntervalSince(last) < 0.3, fraction < 1 { return }
        lastProgressPublish[entry.episodeID] = now
        states[entry.episodeID] = .downloading(fraction)
    }

    fileprivate func completed(taskID: Int, temporaryURL: URL?, statusCode: Int?, error: Error?) {
        guard let entry = tasks.removeValue(forKey: taskID) else {
            if let temporaryURL { try? FileManager.default.removeItem(at: temporaryURL) }
            return
        }
        lastProgressPublish.removeValue(forKey: entry.episodeID)
        if let error {
            if (error as? URLError)?.code == .cancelled {
                active[entry.episodeID] = nil
                return
            }
            fail(entry.episodeID, error.localizedDescription)
            return
        }
        guard let temporaryURL, let statusCode, (200...299).contains(statusCode) else {
            if let temporaryURL { try? FileManager.default.removeItem(at: temporaryURL) }
            fail(entry.episodeID, PodcastNetwork.Failure.httpStatus(statusCode ?? 0).localizedDescription)
            return
        }
        finish(episodeID: entry.episodeID, showID: entry.showID, ext: entry.ext, temporaryURL: temporaryURL)
        pump()
    }

    private func persist(removing fileNames: [String] = []) {
        writes.write(to: indexURL, encode: { [records, directory] in
            for name in fileNames where !name.isEmpty && !name.contains("/") && name != "." && name != ".." {
                try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
            }
            return try JSONEncoder().encode(records)
        })
    }

    func finishPendingWrites() async {
        await Task.detached(priority: .utility) { [writes] in writes.drain() }.value
    }
}

/// 下载会话的回调转回主线程上的下载账。单独一个对象,下载账本身不用继承 NSObject。
private final class PodcastDownloadSessionDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    /// 只在初始化时写一次。
    weak var store: PodcastDownloadStore?

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let fraction = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
        let taskID = downloadTask.taskIdentifier
        let store = self.store
        Task { @MainActor in store?.progress(taskID: taskID, fraction: fraction) }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // 系统在这个回调返回后就删掉临时文件,先挪到自己的临时位置。
        let staged = FileManager.default.temporaryDirectory
            .appendingPathComponent("podcast-\(UUID().uuidString)")
        let moved = (try? FileManager.default.moveItem(at: location, to: staged)) != nil
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode
        let taskID = downloadTask.taskIdentifier
        let store = self.store
        Task { @MainActor in
            store?.completed(taskID: taskID, temporaryURL: moved ? staged : nil, statusCode: status, error: moved ? nil : URLError(.cannotMoveFile))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        let taskID = task.taskIdentifier
        let store = self.store
        Task { @MainActor in store?.completed(taskID: taskID, temporaryURL: nil, statusCode: nil, error: error) }
    }
}
