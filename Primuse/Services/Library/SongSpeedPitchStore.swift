import Foundation
import PrimuseKit

/// 打开了「只用于这首歌」的歌各自的速度与升降调(REQ-495),和整个设过的歌单、专辑(#743)。
///
/// 本机的 JSON 文件是准。每次改动也经键值存储(iCloud KVS)同步到别的设备,一首歌一条、后写者胜、关掉留墓碑
/// (`SongSpeedPitchSyncPolicy`),和播放时间段的同步是同一种做法。`Song.id` 里带着按设备生成的音乐源 id,
/// 所以每条还记着歌名、艺人和长度,在别的设备上、重新加过音乐源以后认得出同一首歌;有一边的长度还不知道时
/// 只认自己的 id(`SongSpeedPitchSyncPolicy.sameSongIDs`)。
///
/// 歌离开曲库时这里不跟着删,再回来照样用;总数有上限(`SongSpeedPitchSyncPolicy.capacity`),
/// 读的时候只按这一首点查,不碰曲库。
@MainActor
@Observable
final class SongSpeedPitchStore {
    /// 按歌曲 id 的记录,含关掉的;至多 `SongSpeedPitchSyncPolicy.capacity` 条。
    private(set) var records: [String: SongSpeedPitchRecord] = [:]
    /// 按 `SpeedPitchCollection.key` 的记录,含关掉的;至多 `SongSpeedPitchSyncPolicy.collectionCapacity` 条。
    private(set) var collections: [String: SongSpeedPitchRecord] = [:]
    /// 歌名加艺人 → 记录的 id,找同一首歌在别的 id 下的记录用;和 `records` 一样有上限。
    @ObservationIgnored private var idsByMatchKey: [String: [String]] = [:]
    /// 手边几首的查找结果,至多 `lookupLimit` 条;记录一变就清空。
    @ObservationIgnored private var lookups: [String: SongSpeedPitchLookup] = [:]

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
            self.storeURL = base.appendingPathComponent("song_speed_pitch.json")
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

/// 一首歌查过一次的结果。歌名、艺人、长度变了(改标签、换成片段)就不算数。
private struct SongSpeedPitchLookup {
    let title: String
    let artist: String?
    let duration: TimeInterval
    let record: SongSpeedPitchRecord?
}

extension SongSpeedPitchStore {
    static let cloudStorageKey = "primuse_song_speed_pitch_v1"
    private static let cloudPushDelay: Duration = .seconds(2)
    private static let lookupLimit = 32

    static let shared = SongSpeedPitchStore()

    // MARK: - 读

    /// 一条也没有(连关掉的都没有):没用过这个功能的人走的都是这一条,后面什么也不查。
    var isEmpty: Bool { records.isEmpty && collections.isEmpty }

    /// 这张歌单、专辑整个设的;没设过为 nil。
    func value(for collection: SpeedPitchCollection) -> MusicSpeedPitch? {
        collections.isEmpty ? nil : collections[collection.key]?.value
    }

    private var state: SongSpeedPitchSyncState {
        SongSpeedPitchSyncState(records: records, collections: collections)
    }

    /// 这首歌自己的速度与升降调;跟着通用值时为 nil。`song` 要给整首的长度,还不知道就是 0:那时只认自己的 id。
    func value(for song: Song) -> MusicSpeedPitch? {
        record(for: song.withoutAppliedPlaybackRange)?.value
    }

    /// 这首歌现在算数的那条,可能是关掉的记录。播放时钟、播放页反复问正在放的和下一首,认法要整理一遍歌名,
    /// 所以查过的先记着。
    private func record(for whole: Song) -> SongSpeedPitchRecord? {
        guard !records.isEmpty else { return nil }
        if let known = lookups[whole.id], known.title == whole.title, known.artist == whole.artistName,
           known.duration == whole.duration { return known.record }
        let found = SongSpeedPitchSyncPolicy.resolvedRecord(
            songID: whole.id,
            songDuration: whole.duration,
            records: records,
            twinIDs: twinIDs(title: whole.title, artist: whole.artistName)
        )
        if lookups.count >= Self.lookupLimit { lookups.removeAll(keepingCapacity: true) }
        lookups[whole.id] = SongSpeedPitchLookup(
            title: whole.title, artist: whole.artistName, duration: whole.duration, record: found
        )
        return found
    }

    private func twinIDs(title: String, artist: String?) -> [String] {
        idsByMatchKey[SongSpeedPitchSyncPolicy.matchKey(title: title, artist: artist)] ?? []
    }

    /// 设置里的列表:单独设过、现在还开着的歌,新设的在前。
    var listed: [SongSpeedPitchSyncPolicy.Listing] {
        SongSpeedPitchSyncPolicy.listed(state)
    }

    var listedCollections: [SongSpeedPitchSyncPolicy.CollectionListing] {
        SongSpeedPitchSyncPolicy.listedCollections(state)
    }

    // MARK: - 改

    /// 整张歌单、专辑的值;nil 是回到通用值。`name` 给设置里的列表和别的设备看,不知道时留着原来的。
    func set(_ value: MusicSpeedPitch?, for collection: SpeedPitchCollection, name: String = "") {
        guard let changed = SongSpeedPitchSyncPolicy.setting(
            value, for: collection, name: name, in: state, now: Date()
        ) else { return }
        collections = changed.collections
        didChangeHere()
    }

    /// 记下这首歌自己的值。`song` 要给整首的长度,别的设备靠它认歌。
    func set(_ value: MusicSpeedPitch, for song: Song) {
        let whole = song.withoutAppliedPlaybackRange
        let current = record(for: whole)
        // 滑杆停在原处也会写一遍同样的数,那不算一次改动。
        guard current?.value != value else { return }
        let written = SongSpeedPitchRecord(
            value: value,
            updatedAt: SongSpeedPitchSyncPolicy.changeDate(now: Date(), replacing: current),
            title: whole.title,
            artist: whole.artistName ?? "",
            songDuration: whole.duration
        )
        if let previous = records[whole.id], previous.title == written.title, previous.artist == written.artist {
            // 拖滑杆时一格写一次:还是这首歌,条数和认法都没变,不用重排。
            records[whole.id] = written
        } else {
            var state = state
            state.records[whole.id] = written
            records = SongSpeedPitchSyncPolicy.capped(state).records
            rebuildIndex()
        }
        didChangeHere()
    }

    /// 打开开关时标签还没读到的歌,现在知道歌名、艺人和长度了就把那条补全。这首歌用的值没有变,不发通知。
    func complete(with song: Song) {
        guard let record = records[song.id],
              let completed = SongSpeedPitchSyncPolicy.completed(
                  record, title: song.title, artist: song.artistName ?? "", songDuration: song.duration
              ) else { return }
        records[song.id] = completed
        rebuildIndex()
        lookups.removeAll(keepingCapacity: true)
        scheduleSave()
        scheduleCloudPush()
    }

    /// 这首歌回到通用值。
    func remove(for song: Song) {
        let whole = song.withoutAppliedPlaybackRange
        turnOff(songID: whole.id, songDuration: whole.duration, title: whole.title, artist: whole.artistName)
    }

    /// 设置里的列表上去掉一首;歌已经不在曲库里也能去掉。
    func remove(_ listing: SongSpeedPitchSyncPolicy.Listing) {
        let song = listing.record
        turnOff(songID: listing.id, songDuration: song.songDuration, title: song.title, artist: song.artist)
    }

    private func turnOff(songID: String, songDuration: TimeInterval, title: String, artist: String?) {
        guard !records.isEmpty else { return }
        let ids = SongSpeedPitchSyncPolicy.sameSongIDs(
            songID: songID,
            songDuration: songDuration,
            records: records,
            twinIDs: twinIDs(title: title, artist: artist)
        )
        let state = state
        let changed = SongSpeedPitchSyncPolicy.turnedOff(ids, in: state, now: Date())
        guard changed != state else { return }
        records = changed.records
        didChangeHere()
    }

    private func didChangeHere() {
        didChange()
        scheduleSave()
        scheduleCloudPush()
    }

    // MARK: - 落盘

    private func load() {
        guard let data = try? Data(contentsOf: storeURL),
              let state = SongSpeedPitchSyncPolicy.decode(data) else { return }
        let kept = SongSpeedPitchSyncPolicy.capped(SongSpeedPitchSyncPolicy.retained(state, now: Date()))
        (records, collections) = (kept.records, kept.collections)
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
        guard let data = SongSpeedPitchSyncPolicy.encode(state) else { return }
        try? data.write(to: storeURL, options: .atomic)
    }

    private func rebuildIndex() {
        var index: [String: [String]] = [:]
        for (id, record) in records {
            index[SongSpeedPitchSyncPolicy.matchKey(title: record.title, artist: record.artist), default: []].append(id)
        }
        idsByMatchKey = index
    }

    private func didChange() {
        lookups.removeAll(keepingCapacity: true)
        NotificationCenter.default.post(name: .primuseSongSpeedPitchDidChange, object: self)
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
        let remote = SongSpeedPitchSyncPolicy.decode(UserDefaults.standard.data(forKey: Self.cloudStorageKey)) ?? .empty
        settle(SongSpeedPitchSyncPolicy.merge(state, remote), over: remote)
    }

    /// 云端那份变了:拿这台没有的,这台有云端没有的才推回去。
    private func mergeCloudCopy() {
        guard let remote = SongSpeedPitchSyncPolicy.decode(UserDefaults.standard.data(forKey: Self.cloudStorageKey)) else { return }
        settle(SongSpeedPitchSyncPolicy.merge(state, remote), over: remote)
    }

    private func settle(_ merged: SongSpeedPitchSyncState, over remote: SongSpeedPitchSyncState) {
        let kept = SongSpeedPitchSyncPolicy.capped(SongSpeedPitchSyncPolicy.retained(merged, now: Date()))
        if kept != state {
            (records, collections) = (kept.records, kept.collections)
            rebuildIndex()
            didChange()
            scheduleSave()
        }
        let upload = SongSpeedPitchSyncPolicy.uploadState(kept)
        guard SongSpeedPitchSyncPolicy.brings(upload, to: remote),
              let data = SongSpeedPitchSyncPolicy.encode(upload) else { return }
        UserDefaults.standard.set(data, forKey: Self.cloudStorageKey)
        CloudKVSSync.shared.markChanged(key: Self.cloudStorageKey)
    }
}

extension Notification.Name {
    /// 有歌单独的速度、升降调变了:在这台设备上改的、去掉的,或者别的设备同步来的。`object` 是那份存档。
    static let primuseSongSpeedPitchDidChange = Notification.Name("primuse.songSpeedPitchDidChange")
}
