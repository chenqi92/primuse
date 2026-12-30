import Foundation
import Observation

/// 各张歌单听到哪了（`PlaylistResumePoint`），存在 `PlaybackProgressDefaults` 的一个键里，只留最近 `PlaylistResumePolicy.capacity` 张。
/// 只记在这台设备上，不随 iCloud 同步。`revision` 只在换了歌、加了或去掉一张歌单时加一：
/// 放着的时候每隔一段写一次秒数，不让看着它的页面跟着重画。
@MainActor
@Observable
public final class PlaylistResumeLedger {
    public private(set) var revision: UInt = 0
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let key: String
    @ObservationIgnored private var points: [String: PlaylistResumePoint]

    public init(defaults: UserDefaults, key: String = PlaylistResumeLedger.storageKey) {
        self.defaults = defaults
        self.key = key
        let stored = defaults.data(forKey: key)
            .flatMap { try? JSONDecoder().decode([PlaylistResumePoint].self, from: $0) } ?? []
        var points: [String: PlaylistResumePoint] = [:]
        for point in stored where !point.playlistID.isEmpty && !point.songID.isEmpty {
            // 日期比较一律比秒数：部分系统测试版缺 Date 的 <=、>=。
            if let existing = points[point.playlistID],
               existing.updatedAt.timeIntervalSinceReferenceDate >= point.updatedAt.timeIntervalSinceReferenceDate { continue }
            points[point.playlistID] = point
        }
        self.points = points
    }
}

extension PlaylistResumeLedger {
    public static let shared = PlaylistResumeLedger(defaults: PlaybackProgressDefaults.store, adopting: .standard)
    public static let storageKey = "primuse.playlistResume.v1"

    /// 打开 `defaults` 里的记录，把旧版本写在 `legacy` 里的并进来（同一张歌单留新的那份），`legacy` 里不再留。
    public convenience init(
        defaults: UserDefaults, adopting legacy: UserDefaults, key: String = PlaylistResumeLedger.storageKey
    ) {
        if legacy !== defaults, let older = legacy.data(forKey: key) {
            func points(in data: Data?) -> [PlaylistResumePoint] {
                data.flatMap { try? JSONDecoder().decode([PlaylistResumePoint].self, from: $0) } ?? []
            }
            let merged = points(in: defaults.data(forKey: key)) + points(in: older)
            if let encoded = try? JSONEncoder().encode(merged) { defaults.set(encoded, forKey: key) }
            legacy.removeObject(forKey: key)
        }
        self.init(defaults: defaults, key: key)
    }

    public func point(for playlistID: String) -> PlaylistResumePoint? {
        _ = revision
        return points[playlistID]
    }

    /// 最近听过的几张歌单，新的在前。
    public func recent(limit: Int) -> [PlaylistResumePoint] {
        _ = revision
        return Array(sortedPoints().prefix(max(0, limit)))
    }

    /// 记下一张歌单的位置。换了一首（或这张歌单原来没记过）时 `revision` 加一，只改秒数时不加。
    public func save(_ point: PlaylistResumePoint) {
        guard !point.playlistID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !point.songID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              point.position.isFinite, point.updatedAt.timeIntervalSinceReferenceDate.isFinite else { return }
        let point = PlaylistResumePoint(
            playlistID: point.playlistID, songID: point.songID, position: max(0, point.position),
            duration: point.duration.isFinite ? max(0, point.duration) : 0, updatedAt: point.updatedAt
        )
        let changedSong = points[point.playlistID]?.songID != point.songID
        points[point.playlistID] = point
        if points.count > PlaylistResumePolicy.capacity {
            for stale in sortedPoints().dropFirst(PlaylistResumePolicy.capacity) {
                points[stale.playlistID] = nil
            }
        }
        persist()
        if changedSong { revision &+= 1 }
    }

    public func remove(playlistID: String) {
        guard points.removeValue(forKey: playlistID) != nil else { return }
        persist()
        revision &+= 1
    }

    private func sortedPoints() -> [PlaylistResumePoint] {
        points.values.sorted {
            let lhs = $0.updatedAt.timeIntervalSinceReferenceDate, rhs = $1.updatedAt.timeIntervalSinceReferenceDate
            return lhs == rhs ? $0.playlistID < $1.playlistID : lhs > rhs
        }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(sortedPoints()) { defaults.set(data, forKey: key) }
    }
}

/// 播放器这边的记录员：从歌单点播的这一段一直记着这张歌单听到哪了。
///
/// - 每次点播都调 `begin`：从歌单点的（全部播放、点一首、继续播放）传歌单 id，别的点播（专辑、搜索、电台……）传 nil，从此不再记。
/// - 换歌时调 `songChanged`：不在这张歌单里的歌（「下一首播放」排进来的别处的歌）不记，也不覆盖原来的位置。
/// - 放着的时候调 `progress`，按 `PlaylistResumePolicy.saveInterval` 写（App 在后台时隔得更久）；暂停、退后台时 `force`。
/// - 整张放完（最后一首正常结束、没开循环）时调 `finished`，下次打开就不再提议接着听。
/// - 「继续播放」先 `arm` 再点播：放上那一首时由 `takeStartPosition` 取出要跳到的秒数。
@MainActor
public final class PlaylistResumeRecorder {
    public static let shared = PlaylistResumeRecorder(ledger: .shared)

    public let ledger: PlaylistResumeLedger
    public private(set) var playlistID: String?
    private var songID: String?
    private var lastSave: Date?
    private var armed: (playlistID: String, songID: String, position: Double)?
    /// 刚放上「继续播放」的那首时，跳过去之前时钟还在开头：这段时间里比目标早的秒数不写，免得把记下的位置冲掉。
    private var protected: (songID: String, position: Double, until: Date)?

    public init(ledger: PlaylistResumeLedger) {
        self.ledger = ledger
    }
}

extension PlaylistResumeRecorder {
    /// 现在是不是在记一张歌单。
    public var isRecording: Bool { playlistID != nil }

    /// 「继续播放」：接着要点播这张歌单、从这一首开始，放上它时跳到 `position` 秒（0 是从开头）。
    public func arm(playlistID: String, songID: String, position: Double) {
        armed = (playlistID, songID, max(0, position.isFinite ? position : 0))
    }

    /// 一次新的点播开始了。
    public func begin(playlistID: String?) {
        let id = playlistID.flatMap { $0.isEmpty ? nil : $0 }
        if let armed, armed.playlistID != id { self.armed = nil }
        self.playlistID = id
        songID = nil
        lastSave = nil
        protected = nil
    }

    /// 播放器换到了这一首。`isMember`：这首在不在这张歌单里。
    public func songChanged(to songID: String?, isMember: Bool, duration: Double = 0, now: Date = Date()) {
        guard let playlistID, songID != self.songID else { return }
        guard let songID, isMember else {
            self.songID = nil
            return
        }
        self.songID = songID
        var position = 0.0
        if let armed, armed.songID == songID {
            position = armed.position
            if position > 0 { protected = (songID, position, now.addingTimeInterval(10)) }
        } else {
            armed = nil
            protected = nil
        }
        ledger.save(PlaylistResumePoint(
            playlistID: playlistID, songID: songID, position: position,
            duration: duration.isFinite ? max(0, duration) : 0, updatedAt: now
        ))
        lastSave = now
    }

    /// 放到哪了。不是正在记的那首、或者离上次写还不到 `interval` 秒就什么也不做。
    public func progress(
        songID: String, position: Double, duration: Double, force: Bool,
        every interval: TimeInterval = PlaylistResumePolicy.saveInterval, now: Date = Date()
    ) {
        guard let playlistID, songID == self.songID, position.isFinite else { return }
        if let protected, protected.songID == songID {
            if position >= protected.position - 3
                || now.timeIntervalSinceReferenceDate >= protected.until.timeIntervalSinceReferenceDate {
                self.protected = nil
            } else {
                return
            }
        }
        if !force, let lastSave, now.timeIntervalSince(lastSave) < interval { return }
        ledger.save(PlaylistResumePoint(
            playlistID: playlistID, songID: songID, position: max(0, position),
            duration: duration.isFinite ? max(0, duration) : 0, updatedAt: now
        ))
        lastSave = now
    }

    /// 整张歌单放完了。
    public func finished() {
        guard let playlistID else { return }
        ledger.remove(playlistID: playlistID)
        songID = nil
        protected = nil
    }

    /// 放上这一首时调一次：是「继续播放」的那一首就返回要跳到的秒数（大于 0），用过即清。
    public func takeStartPosition(for songID: String) -> Double? {
        guard let armed, armed.songID == songID, armed.playlistID == playlistID else { return nil }
        self.armed = nil
        return armed.position > 0 ? armed.position : nil
    }
}
