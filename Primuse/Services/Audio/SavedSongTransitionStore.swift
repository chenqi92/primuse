import Foundation
import PrimuseKit

/// 用户存下的「这一首接那一首」的过渡(#519 第二步)。
///
/// 本机的 JSON 文件是准。每次改动也经键值存储(iCloud KVS)同步到别的设备,按一对歌后写者胜、删除留墓碑
/// (`SavedSongTransitionPolicy`),和播放时间段的同步是同一种做法。最多存 500 对(`capacity`),
/// 整份编码后一两百 KB;上传时超过 128 KB 先裁最旧的,本机这份不裁。
/// 读的时候只按这一对歌的 id(或别的设备上同一对歌的认法)点查,不碰曲库。
@MainActor
@Observable
final class SavedSongTransitionStore {
    /// 按一对歌的记录,含删除记录;至多 `SavedSongTransitionPolicy.capacity` 条。
    private(set) var records: [SavedTransitionPair: SavedSongTransitionRecord] = [:]
    /// 每改一次加一;播放器把它算进边界决定的缓存键,改了、删了、别的设备同步来了都会重新决定。
    private(set) var revision = 0
    /// 一对歌的认法 → 记录,找别的设备上同一对歌用;和 `records` 一样有上限。
    @ObservationIgnored private var pairsByMatchKey: [String: [SavedTransitionPair]] = [:]
    /// 随机播放往下接用的「哪首能接哪首」(#519 第三步):只收还在的过渡,和 `records` 一起重建;试听草稿不算。
    @ObservationIgnored private(set) var shuffleLinks = SavedTransitionLinks.empty
    /// 编辑器「试听」时临时用的草稿:不落盘、不同步,编辑器关掉就清掉。
    @ObservationIgnored private(set) var preview: SavedSongTransitionRecord?

    private let storeURL: URL
    private let syncsThroughICloud: Bool
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var cloudPushTask: Task<Void, Never>?
    @ObservationIgnored private var isRegisteredWithCloud = false

    /// `storeURL` 给测试用;App 用 `shared`,只有它同步。
    init(storeURL: URL? = nil) {
        syncsThroughICloud = storeURL == nil
        if let storeURL {
            self.storeURL = storeURL
        } else {
            let base = FileManager.default.primuseDirectoryURL(for: .applicationSupportDirectory)
                .appendingPathComponent("Primuse", isDirectory: true)
            try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            self.storeURL = base.appendingPathComponent("saved_song_transitions.json")
        }
        load()
        if syncsThroughICloud {
            // 整份由这里自己合并:云端那份和本机不一样时总是先拉下来合,合出云端没有的再推上去。
            CloudKVSSync.shared.registerMerging(key: Self.cloudStorageKey) { [weak self] in
                guard let self else { return }
                if self.isRegisteredWithCloud {
                    self.mergeCloudCopy()
                } else {
                    // 第一次 reload 在 `registerMerging` 里面就跑了,那时 `shared` 还没建完。
                    Task { @MainActor [weak self] in self?.mergeCloudCopy() }
                }
            }
            isRegisteredWithCloud = true
        }
    }
}

extension SavedSongTransitionStore {
    static let cloudStorageKey = "primuse_saved_song_transitions_v1"
    private static let cloudPushDelay: Duration = .seconds(2)

    static let shared = SavedSongTransitionStore()

    /// 一首歌在记录里的样子:整首(不带播放时间段)的 id、歌名、艺人、长度。
    static func reference(_ song: Song) -> SavedTransitionSong {
        let whole = song.withoutAppliedPlaybackRange
        return SavedTransitionSong(id: whole.id, title: whole.title, artist: whole.artistName ?? "", duration: whole.duration)
    }

    // MARK: - 读

    /// 从 `from` 接到 `to` 的过渡;没有、或者最新的那份是删除时为 nil。试听中的草稿优先。
    func transition(from: Song, to: Song) -> SavedSongTransition? {
        let fromRef = Self.reference(from)
        let toRef = Self.reference(to)
        if let preview, preview.pair == SavedTransitionPair(from: fromRef.id, to: toRef.id) {
            return preview.transition
        }
        return storedRecord(from: fromRef, to: toRef)?.transition
    }

    private func storedRecord(from: SavedTransitionSong, to: SavedTransitionSong) -> SavedSongTransitionRecord? {
        guard !records.isEmpty else { return nil }
        return SavedSongTransitionPolicy.resolvedRecord(
            from: from,
            to: to,
            records: records,
            twinPairs: pairsByMatchKey[SavedSongTransitionPolicy.matchKey(from: from, to: to)] ?? []
        )
    }

    /// 一份也没有(连删除记录和试听草稿都没有):播放器在定时淡入淡出里先看这个,省掉每处边界的决定。
    var isEmpty: Bool { records.isEmpty && preview == nil }

    /// 设置里的列表:同一对歌只列一条,新存的在前。
    var listed: [SavedSongTransitionRecord] {
        SavedSongTransitionPolicy.listed(SavedSongTransitionState(records: records))
    }

    // MARK: - 改

    /// 存下(同一对歌再存就换掉)。
    func save(_ transition: SavedSongTransition, from: Song, to: Song) {
        write(SavedSongTransitionRecord(
            from: Self.reference(from),
            to: Self.reference(to),
            transition: SavedSongTransitionPolicy.sanitized(transition),
            updatedAt: Date()
        ))
    }

    func delete(from: Song, to: Song) {
        let target = SavedSongTransitionRecord(
            from: Self.reference(from), to: Self.reference(to), transition: nil, updatedAt: Date()
        )
        delete(target)
    }

    /// 删掉这一对歌:连同别的设备上同一对歌的那几份一起记成删除,免得它们又冒出来。
    func delete(_ record: SavedSongTransitionRecord) {
        let state = SavedSongTransitionState(records: records)
        var pairs = SavedSongTransitionPolicy.samePairs(as: record, in: state)
        if !pairs.contains(record.pair) { pairs.append(record.pair) }
        let now = Date()
        var changed = false
        for pair in pairs {
            let existing = records[pair]
            guard existing == nil || existing?.transition != nil else { continue }
            records[pair] = SavedSongTransitionRecord(
                from: existing?.from ?? record.from,
                to: existing?.to ?? record.to,
                transition: nil,
                updatedAt: now
            )
            changed = true
        }
        guard changed else { return }
        didChangeRecords()
    }

    /// 编辑器试听用的草稿;nil 清掉。
    func setPreview(_ transition: SavedSongTransition?, from: Song, to: Song) {
        preview = transition.map {
            SavedSongTransitionRecord(
                from: Self.reference(from),
                to: Self.reference(to),
                transition: SavedSongTransitionPolicy.sanitized($0),
                updatedAt: Date()
            )
        }
        revision &+= 1
    }

    func clearPreview() {
        guard preview != nil else { return }
        preview = nil
        revision &+= 1
    }

    private func write(_ record: SavedSongTransitionRecord) {
        guard records[record.pair] != record else { return }
        records[record.pair] = record
        didChangeRecords()
    }

    private func didChangeRecords() {
        records = SavedSongTransitionPolicy.capped(SavedSongTransitionState(records: records)).records
        rebuildIndex()
        revision &+= 1
        scheduleSave()
        scheduleCloudPush()
    }

    // MARK: - 落盘

    private func load() {
        guard let data = try? Data(contentsOf: storeURL),
              let state = SavedSongTransitionPolicy.decode(data) else { return }
        records = SavedSongTransitionPolicy.capped(SavedSongTransitionPolicy.retained(state, now: Date())).records
        rebuildIndex()
    }

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            self?.saveNow()
        }
    }

    func saveNow() {
        saveTask?.cancel()
        saveTask = nil
        guard let data = SavedSongTransitionPolicy.encode(SavedSongTransitionState(records: records)) else { return }
        try? data.write(to: storeURL, options: .atomic)
    }

    private func rebuildIndex() {
        var index: [String: [SavedTransitionPair]] = [:]
        for (pair, record) in records {
            index[SavedSongTransitionPolicy.matchKey(from: record.from, to: record.to), default: []].append(pair)
        }
        pairsByMatchKey = index
        shuffleLinks = records.isEmpty ? .empty : SavedTransitionLinks(records: listed)
    }

    // MARK: - iCloud

    private func scheduleCloudPush() {
        guard syncsThroughICloud else { return }
        cloudPushTask?.cancel()
        cloudPushTask = Task { [weak self] in
            try? await Task.sleep(for: Self.cloudPushDelay)
            guard !Task.isCancelled else { return }
            self?.pushToCloudNow()
        }
    }

    /// 推之前先和云端那份合并,推上去的永远不会盖掉别的设备这台还没见过的记录。
    private func pushToCloudNow() {
        cloudPushTask = nil
        guard syncsThroughICloud else { return }
        let remote = SavedSongTransitionPolicy.decode(UserDefaults.standard.data(forKey: Self.cloudStorageKey)) ?? .empty
        settle(SavedSongTransitionPolicy.merge(SavedSongTransitionState(records: records), remote), over: remote)
    }

    /// 云端那份变了:拿这台没有的,这台有云端没有的才推回去。
    private func mergeCloudCopy() {
        guard let remote = SavedSongTransitionPolicy.decode(UserDefaults.standard.data(forKey: Self.cloudStorageKey)) else { return }
        settle(SavedSongTransitionPolicy.merge(SavedSongTransitionState(records: records), remote), over: remote)
    }

    private func settle(_ merged: SavedSongTransitionState, over remote: SavedSongTransitionState) {
        let kept = SavedSongTransitionPolicy.capped(SavedSongTransitionPolicy.retained(merged, now: Date()))
        if kept.records != records {
            records = kept.records
            rebuildIndex()
            revision &+= 1
            scheduleSave()
        }
        let upload = SavedSongTransitionPolicy.uploadState(kept)
        guard SavedSongTransitionPolicy.brings(upload, to: remote),
              let data = SavedSongTransitionPolicy.encode(upload) else { return }
        UserDefaults.standard.set(data, forKey: Self.cloudStorageKey)
        CloudKVSSync.shared.markChanged(key: Self.cloudStorageKey)
    }
}
